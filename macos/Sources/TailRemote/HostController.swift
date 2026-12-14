import AppKit
import IOKit
import ServiceManagement

@MainActor
final class HostController {
    static let localDeviceType: String = {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if battery != IO_OBJECT_NULL {
            IOObjectRelease(battery)
            return "laptop"
        }
        return "desktop"
    }()
    let displays = PlatformDisplays()
    let transfer = PlatformTransfer()
    let dropProbe = DropTargetProbe()
    private var deviceName: String { Host.current().localizedName ?? "Mac" }
    var access: TSAccess?
    var networkError: String?
    var displayError: String?
    var directConfig: DirectNetworkConfig = SettingsStore.loadDirectNetwork()
    private var directListening = false
    var directError: String?
    var onDirectConfigChanged: ((DirectNetworkConfig) async throws -> Void)?
    private var directUpdating = false
    private var directWaiters: [CheckedContinuation<Void, Never>] = []
    private var restoreTask: Task<Void, Never>?
    lazy var media: MediaEngine = {
        let engine = MediaEngine()
        engine.onAllSessionsClosed = { [weak self] in
            self?.scheduleDisplayRestore()
        }
        LocalInputGuard.shared.start()
        LocalInputGuard.shared.onEscape = { [weak self] in self?.localTakeover() }
        engine.onSessionCountChanged = { [weak self] count in
            self?.transfer.setWatching(count > 0)
        }
        transfer.onClipboardEvent = { [weak engine] json in
            engine?.broadcast(json)
        }
        AppUpdater.shared.onStateChanged = { [weak engine] update in
            if let data = try? JSONSerialization.data(withJSONObject: ["type": "host-update-state", "update": update]),
               let json = String(data: data, encoding: .utf8) {
                engine?.broadcast(json)
            }
        }
        return engine
    }()

    /// Escape at the Mac: end the remote session and give the person there their displays back.
    private func localTakeover() {
        guard displays.isConsolidated, !displays.consolidationSuspended else { return }
        displays.noteLocalTakeover()
        ForkLog.write("local takeover: Escape pressed at the Mac")
        restoreTask?.cancel()
        media.closeAll(reason: "taken back at the Mac")
        restoreTask?.cancel()
        restoreTask = Task { [weak self] in
            guard let self else { return }
            await self.displays.releaseConsolidation()
            self.displays.removeSessionVirtual()
            await self.displays.restorePhysicalModes()
            LocalInputGuard.speak("Remote session ended.")
        }
    }

    private func scheduleDisplayRestore() {
        restoreTask?.cancel()
        restoreTask = Task { [weak self] in
            // Virtual display teardown grace period.
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.media.sessionCount == 0 else { return }
            await self.displays.releaseConsolidation()
            guard !Task.isCancelled, self.media.sessionCount == 0 else { return }
            self.displays.removeSessionVirtual()
            await self.displays.restorePhysicalModes()
        }
    }

    func updateDirect(enabled: Bool? = nil, port: UInt16? = nil, rotateToken: Bool = false) async throws -> DirectNetworkConfig {
        if directUpdating {
            await withCheckedContinuation { directWaiters.append($0) }
        }
        directUpdating = true
        defer {
            if directWaiters.isEmpty { directUpdating = false }
            else { directWaiters.removeFirst().resume() }
        }
        var next = directConfig
        if let enabled { next.enabled = enabled }
        if let port {
            guard port >= 1024, port != TSAccess.localPort, port != UInt16(TSAccess.remotePort) else {
                throw PlatformError("Direct port must be between 1024 and 65535 (excluding 7443 and 17581).", status: 400)
            }
            next.port = port
        }
        if rotateToken || (next.enabled && next.token.isEmpty) {
            next.token = DirectNetworkConfig.generateToken()
        }
        do {
            try await onDirectConfigChanged?(next)
            do {
                try SettingsStore.saveDirectNetwork(next)
            } catch {
                try? await onDirectConfigChanged?(directConfig)
                throw error
            }
            if !next.enabled || next.token != directConfig.token {
                media.endDirectViewers()
            }
            directListening = next.enabled
            directConfig = next
            directError = nil
            return next
        } catch {
            directError = error.localizedDescription
            throw error
        }
    }

    func directStatusPayload(includeToken: Bool) -> [String: Any] {
        let ifaces = DirectNetwork.interfaces()
        let addresses = ifaces.map { iface -> [String: Any] in
            var row: [String: Any] = [
                "interface": iface.name,
                "address": iface.address,
                "label": iface.label,
                "url": DirectNetwork.baseURL(ip: iface.address, port: directConfig.port)
            ]
            if includeToken && !directConfig.token.isEmpty {
                row["shareUrl"] = DirectNetwork.shareURL(ip: iface.address, port: directConfig.port, token: directConfig.token)
            }
            return row
        }
        var payload: [String: Any] = [
            "enabled": directConfig.enabled,
            "listening": directListening,
            "port": Int(directConfig.port),
            "addresses": addresses
        ]
        if let directError { payload["error"] = directError }
        if includeToken && !directConfig.token.isEmpty {
            payload["token"] = directConfig.token
            payload["urls"] = ifaces.map { DirectNetwork.shareURL(ip: $0.address, port: directConfig.port, token: directConfig.token) }
        }
        return payload
    }

    private static let supportedFrameRates = [30, 60, 90, 120]

    func handle(_ req: HostRequest) async -> HostResponse {
        do {
            let response: Any
            switch (req.method, req.path) {
            case ("GET", "/api/device"):
                var devicePayload: [String: Any] = [
                    "service": "tailremote",
                    "name": deviceName,
                    "deviceType": Self.localDeviceType,
                    "viewing": media.hasViewer(address: req.clientIP),
                ]
                if !req.direct {
                    devicePayload["lan"] = WakeOnLAN.activeLANInterfaces().map(\.dictionary)
                }
                response = devicePayload
            case ("GET", "/api/control-state"):
                response = ["viewing": media.hasViewer(address: req.clientIP)]
            case ("POST", "/api/control-state"):
                media.endViewers(address: req.clientIP)
                response = ["viewing": false]
            case ("GET", "/api/status"):
                let permissions = PlatformPermissions.status()
                let localLANs = WakeOnLAN.activeLANInterfaces()
                var status: [String: Any] = [
                    "name": deviceName,
                    "platform": "macos",
                    "url": access?.url.absoluteString as Any,
                    "sameDevice": req.local || (!req.direct && req.clientIP.map { access?.addresses.contains($0) == true } == true),
                    "networkError": networkError as Any, "displayError": displayError as Any,
                    "screenRecording": permissions["screen"] ?? false,
                    "accessibility": permissions["control"] ?? false,
                    "launchAtLogin": SMAppService.mainApp.status == .enabled,
                    "connections": media.sessionCount, "sessions": await media.sessionSummaries(),
                    "displays": displays.list(),
                    "consolidate": ["enabled": displays.consolidateEnabled, "active": displays.isConsolidated, "suspended": displays.consolidationSuspended,
                                    "type": displays.preferredVirtualType],
                    "codecs": media.supportedCodecs, "localSettings": req.local,
                    "update": AppUpdater.shared.remoteStatusPayload(),
                    "direct": directStatusPayload(includeToken: req.local),
                    "lan": localLANs.map(\.dictionary)
                ]
                if !req.direct {
                    let wakeable = wakeablePeersPayload(localLANs: localLANs)
                    if !wakeable.isEmpty { status["wakeablePeers"] = wakeable }
                }
                if let error = media.lastSessionError { status["lastSessionError"] = error }
                response = status
            case ("POST", "/api/wake"):
                guard !req.direct else { throw PlatformError("Tailnet access required.", status: 403) }
                let body = try JSONObject.decode(req.body)
                let result: WakeResult
                if req.local, let peerQuery = try JSONObject.optString(body, "peer"), !peerQuery.isEmpty {
                    let cached = WakeOnLAN.findCachedPeer(matching: peerQuery)
                    let targetInterfaces = WakeOnLAN.resolveInterfaces(for: peerQuery, cached: cached)
                    if !targetInterfaces.isEmpty {
                        let localLANs = WakeOnLAN.activeLANInterfaces()
                        var hasLocalMatch = false
                        for iface in targetInterfaces {
                            if WakeOnLAN.matchesSubnet(interfaces: localLANs, subnet: iface.subnet, ip: iface.ip) {
                                hasLocalMatch = true
                                break
                            }
                        }
                        let discovered = hasLocalMatch ? [] : ((try? await PeerDiscovery.discover(recent: [:], nodes: access?.peers)) ?? [])
                        result = try await WakeOnLAN.wakeInterfaces(
                            targetInterfaces, onlinePeers: discovered, localDeviceName: deviceName, localLANs: localLANs
                        )
                    } else if let mac = WakeOnLAN.normalizeMAC(peerQuery) {
                        try WakeOnLAN.sendMagicPacket(mac: mac, broadcast: nil)
                        result = WakeResult(mac: mac, via: deviceName, relayed: false)
                    } else {
                        throw PlatformError("No cached MAC address found for '\(peerQuery)'.", status: 404)
                    }
                } else {
                    guard let rawMAC = body["mac"] as? String, let mac = WakeOnLAN.normalizeMAC(rawMAC) else {
                        throw PlatformError("Invalid MAC address. Expected XX:XX:XX:XX:XX:XX.", status: 400)
                    }
                    try WakeOnLAN.sendMagicPacket(mac: mac, broadcast: try JSONObject.optString(body, "broadcast"))
                    result = WakeResult(mac: mac, via: deviceName, relayed: false)
                }
                response = ["ok": true, "mac": result.mac, "via": result.via, "relayed": result.relayed]
            case ("POST", "/api/update/check"):
                guard req.local else { throw PlatformError("Local access required.", status: 403) }
                let checkError = await AppUpdater.shared.checkForUpdates(manual: true, showAlerts: false)
                var payload: [String: Any] = [
                    "ok": checkError == nil,
                    "update": AppUpdater.shared.remoteStatusPayload(),
                ]
                if let checkError { payload["error"] = checkError }
                response = payload
            case ("POST", "/api/update/install"):
                guard AppUpdater.shared.installAvailableForRemote() else {
                    throw PlatformError("No update available.", status: 409)
                }
                response = ["update": AppUpdater.shared.remoteStatusPayload()]
            case ("POST", "/api/direct"):
                guard req.local else { throw PlatformError("Local access required.", status: 403) }
                let body = try JSONObject.decode(req.body)
                let enabled = try JSONObject.optBool(body, "enabled")
                let rotateToken = try JSONObject.optBool(body, "rotateToken") == true
                var portValue: UInt16?
                if let p = try JSONObject.optInt(body, "port") {
                    guard (1024...65535).contains(p) else {
                        throw PlatformError("Direct port must be between 1024 and 65535.", status: 400)
                    }
                    portValue = UInt16(p)
                }
                _ = try await updateDirect(enabled: enabled, port: portValue, rotateToken: rotateToken)
                response = directStatusPayload(includeToken: true)
            case ("POST", "/api/offer"):
                do {
                    PlatformPower.wakeDisplay()
                    let o = try JSONObject.decode(req.body)
                    guard let sdp = o["sdp"] as? String,
                          let displayID = o["displayID"] as? String,
                          let fps = JSONObject.int(o, "fps"),
                          let audio = JSONObject.bool(o, "audio") else {
                        throw PlatformError("Invalid offer payload.", status: 400)
                    }
                    if displayID == PlatformDisplays.sessionDisplayID && displays.sessionModeAvailable {
                        // A reconnect inside the restore grace period keeps the consolidated desktop.
                        restoreTask?.cancel()
                        await displays.consolidate()
                    }
                    guard let display = displays.resolve(displayID) else {
                        throw PlatformError("This display is unavailable.", status: 404)
                    }
                    guard Self.supportedFrameRates.contains(fps) else {
                        throw PlatformError("Unsupported frame rate.", status: 400)
                    }
                    let maxBitrateMbps = try JSONObject.optInt(o, "maxBitrateMbps")
                    let showCursor = try JSONObject.optBool(o, "showCursor") == true
                    let codec = try JSONObject.optString(o, "codec")
                    let preferredCodec = try JSONObject.optString(o, "preferredCodec")
                    let hevcLevel = try JSONObject.optInt(o, "hevcLevel")
                        .flatMap { CaptureLimits.hevcLevels.keys.contains($0) ? $0 : nil }
                    let rawMaxWidth = try JSONObject.optInt(o, "maxWidth")
                    let rawMaxHeight = try JSONObject.optInt(o, "maxHeight")
                    let maxCaptureSize: (width: Int, height: Int)? =
                        if let mw = rawMaxWidth, let mh = rawMaxHeight, mw > 0, mh > 0 {
                            (width: max(320, mw), height: max(320, mh))
                        } else {
                            nil
                        }
                    let trace = try JSONObject.optBool(o, "trace") == true
                    let switchDirection = (try JSONObject.optBool(o, "switchDirection") == true) && !req.direct
                    let hostIPs: [String]
                    let viewer: TSAccess.Node?
                    if req.direct {
                        guard directConfig.enabled, req.directToken == directConfig.token else {
                            throw PlatformError("Direct access has expired.", status: 401)
                        }
                        guard let hostIP = DirectNetwork.resolveHostIP(hostHeader: req.hostHeader, clientIP: req.clientIP) else {
                            throw PlatformError("No active IPv4 interface available for Direct Network.", status: 500)
                        }
                        hostIPs = [hostIP]
                        viewer = nil
                    } else {
                        let link: TSAccess.Link
                        if let cached = try access?.cachedLink(from: req.clientIP) {
                            link = cached
                        } else {
                            link = try await TSAccess.link(from: req.clientIP)
                        }
                        hostIPs = link.hostIPs
                        viewer = link.viewer
                    }
                    let result = try await media.answer(
                        sdp: sdp, displayID: display, fps: fps,
                        maxBitrateMbps: maxBitrateMbps, showCursor: showCursor,
                        codec: codec, preferredCodec: preferredCodec, hevcLevel: hevcLevel,
                        maxCaptureSize: maxCaptureSize, audio: audio,
                        hostIPs: hostIPs, viewer: viewer, direct: req.direct,
                        switchDirection: switchDirection, trace: trace
                    )
                    response = ["sessionID": result.sessionID, "sdp": result.sdp]
                    let gotMainInstead = displayID == PlatformDisplays.sessionDisplayID && !displays.isConsolidated
                    if displays.isConsolidatedAlias(displayID) || displays.isRemovedSessionVirtual(displayID) || gotMainInstead {
                        // The viewer asked for a display that is off or gone and got another one;
                        // have it re-read the display list so its display menu shows the right name.
                        Task { [weak self] in
                            try? await Task.sleep(for: .seconds(3))
                            self?.media.broadcast("display-configuration-changed")
                        }
                    }
                } catch {
                    media.lastSessionError = error.localizedDescription
                    throw error
                }
            case ("POST", let p) where p.hasPrefix("/api/sessions/"):
                let parts = p.split(separator: "/")
                guard parts.count == 4 else { throw PlatformError("Unknown endpoint.", status: 404) }
                let sessionID = String(parts[2])
                let action = parts[3]
                let body = try JSONObject.decode(req.body)
                if action == "audio" {
                    guard let sdp = body["sdp"] as? String else {
                        throw PlatformError("Invalid audio offer.", status: 400)
                    }
                    guard let answer = try await media.enableAudio(sessionID: sessionID, sdp: sdp) else {
                        throw PlatformError("Session closed.", status: 404)
                    }
                    response = ["sdp": answer]
                } else if action == "stream" || action == "display" {
                    let maxBitrateMbps = try JSONObject.optInt(body, "maxBitrateMbps")
                    let updateBitrate = try JSONObject.optBool(body, "updateBitrate") == true
                    let fps = try JSONObject.optInt(body, "fps")
                    let showCursor = try JSONObject.optBool(body, "showCursor")
                    if let fps, !Self.supportedFrameRates.contains(fps) {
                        throw PlatformError("Unsupported frame rate.", status: 400)
                    }
                    let targetDisplay: CGDirectDisplayID?
                    var leftSessionDisplay: CGDirectDisplayID?
                    if action == "display" {
                        guard let requested = try JSONObject.optString(body, "displayId") else {
                            throw PlatformError("Display not found.", status: 404)
                        }
                        if requested == PlatformDisplays.sessionDisplayID && displays.sessionModeAvailable && !displays.isConsolidated {
                            // Physical -> virtual desktop: move the stream onto the new session display
                            // before the physical displays go off, so the capture survives.
                            restoreTask?.cancel()
                            await displays.consolidate { [weak self] vid in
                                _ = try? await self?.media.switchDisplay(
                                    sessionID: sessionID, displayID: vid, maxBitrateMbps: maxBitrateMbps,
                                    updateBitrate: updateBitrate, fps: fps, showCursor: showCursor)
                            }
                            ForkLog.write("session \(sessionID.prefix(8)) switched to the virtual desktop")
                        } else if displays.isConsolidated && displays.isConsolidatedAlias(requested) {
                            // Virtual desktop -> physical display: turn the displays back on first; the
                            // session display goes once nothing streams from it.
                            leftSessionDisplay = displays.resolve(PlatformDisplays.sessionDisplayID)
                            await displays.releaseConsolidation()
                            ForkLog.write("session \(sessionID.prefix(8)) switched to physical display \(requested)")
                        }
                        guard let resolved = displays.resolve(requested) else {
                            throw PlatformError("Display not found.", status: 404)
                        }
                        targetDisplay = resolved
                    } else {
                        targetDisplay = nil
                    }
                    let ok: Bool
                    if let targetDisplay {
                        ok = try await media.switchDisplay(
                            sessionID: sessionID, displayID: targetDisplay,
                            maxBitrateMbps: maxBitrateMbps, updateBitrate: updateBitrate,
                            fps: fps, showCursor: showCursor
                        )
                    } else {
                        ok = try await media.updateStream(
                            sessionID: sessionID, maxBitrateMbps: maxBitrateMbps,
                            updateBitrate: updateBitrate, fps: fps, showCursor: showCursor
                        )
                    }
                    guard ok else { throw PlatformError("Session closed.", status: 404) }
                    if let leftSessionDisplay, !media.isShowing(displayID: leftSessionDisplay) {
                        displays.removeSessionVirtual()
                    }
                    response = [:] as [String: String]
                } else {
                    throw PlatformError("Unknown endpoint.", status: 404)
                }
            case ("GET", let p) where p.hasPrefix("/api/sessions/") && p.hasSuffix("/stats"):
                let path = p.split(separator: "/")
                guard path.count == 4, let stats = await media.stats(sessionID: String(path[2])) else {
                    throw PlatformError("Session closed.", status: 404)
                }
                response = stats
            case ("DELETE", let p) where p.hasPrefix("/api/sessions/"):
                media.close(sessionID: String(p.dropFirst("/api/sessions/".count)), reason: "viewer closed it")
                response = [:] as [String: String]
            case ("GET", "/api/drop-target"), ("POST", "/api/drop-target"):
                let x: Double?, y: Double?, displayParam: String?
                if req.method == "POST" {
                    let payload = try JSONObject.decode(req.body)
                    x = JSONObject.double(payload, "x")
                    y = JSONObject.double(payload, "y")
                    displayParam = payload["display"] as? String
                } else {
                    x = req.query["x"].flatMap(Double.init)
                    y = req.query["y"].flatMap(Double.init)
                    displayParam = req.query["display"]
                }
                guard let normX = x, let normY = y, normX.isFinite, normY.isFinite else {
                    throw PlatformError("Supply finite x and y coordinates.", status: 400)
                }
                let displayID = displayParam.flatMap { displays.resolve($0) } ?? CGMainDisplayID()
                let probed = await dropProbe.probe(normX: normX, normY: normY, displayID: displayID)
                if probed.kind == "folder", let folderPath = probed.path {
                    transfer.registerProbedFolder(folderPath)
                }
                response = probed.jsonObject
            case ("GET", "/api/clipboard"):
                response = ["text": transfer.clipboardText()]
            case ("POST", "/api/clipboard"):
                let payload = try JSONObject.decode(req.body)
                let html = payload["html"] as? String
                let text = payload["text"] as? String
                if html != nil || text != nil {
                    try transfer.setClipboardContent(text: text, html: html)
                    response = [:] as [String: String]
                } else if let files = payload["files"] as? [String] {
                    try transfer.setClipboardFiles(files)
                    if payload["paste"] as? Bool == true,
                       let normX = JSONObject.double(payload, "x"),
                       let normY = JSONObject.double(payload, "y"),
                       normX.isFinite, normY.isFinite {
                        let displayID = (payload["display"] as? String).flatMap { displays.resolve($0) } ?? CGMainDisplayID()
                        response = ["pasted": await dropProbe.pasteAt(normX: normX, normY: normY, displayID: displayID)]
                    } else {
                        response = [:] as [String: String]
                    }
                } else {
                    throw PlatformError("Expected clipboard text, html, or files.", status: 400)
                }
            case ("POST", "/api/virtual-type"):
                // The Desktop | Extra switch on the virtual display's row converts it in place.
                let v = try JSONObject.decode(req.body)
                guard let type = v["type"] as? String, type == "desktop" || type == "extra" else {
                    throw PlatformError("Supply type: desktop or extra.", status: 400)
                }
                switch (displays.currentVirtualType, type) {
                case ("desktop", "extra"):
                    try displays.setConsolidateEnabled(false)
                    restoreTask?.cancel()
                    if displays.isConsolidated { await displays.releaseConsolidation() }
                    try displays.makeVirtualPermanent()
                case ("extra", "desktop"):
                    guard !displays.consolidationSuspended else {
                        throw PlatformError("The Mac was just taken back locally; try again in a few minutes.", status: 409)
                    }
                    try displays.makeVirtualSession()
                    try displays.setConsolidateEnabled(true)
                    restoreTask?.cancel()
                    if media.sessionCount > 0 {
                        // Streams on a physical display move to the virtual one before those go off.
                        _ = await displays.consolidate { [weak self] vid in await self?.media.moveAllSessions(to: vid) }
                    } else {
                        displays.removeSessionVirtual()
                    }
                default:
                    break
                }
                try displays.setPreferredVirtualType(type)
                response = ["type": type]
            case ("POST", "/api/consolidate"):
                // The viewer's "+ Virtual desktop" row turns this on; the × on TailRemote Display turns it off.
                let v = try JSONObject.decode(req.body)
                guard let enabled = JSONObject.bool(v, "enabled") else {
                    throw PlatformError("Supply enabled.", status: 400)
                }
                if enabled, displays.resolve("virtual") != nil, !displays.sessionModeAvailable, !displays.isConsolidated {
                    throw PlatformError("Remove the extra virtual display first.", status: 409)
                }
                try displays.setConsolidateEnabled(enabled)
                ForkLog.write("virtual desktop turned \(enabled ? "on" : "off") from the viewer")
                response = ["enabled": displays.consolidateEnabled]
            case ("DELETE", "/api/displays/\(PlatformDisplays.sessionDisplayID)"):
                // The viewer then switches to a physical display, which restores the Mac's displays.
                try displays.setConsolidateEnabled(false)
                ForkLog.write("virtual desktop turned off from the viewer")
                response = [:] as [String: String]
            case ("POST", "/api/displays"):
                let v = try JSONObject.decode(req.body)
                guard let width = JSONObject.int(v, "width"),
                      let height = JSONObject.int(v, "height"),
                      let hiDPI = JSONObject.bool(v, "hiDPI") else {
                    throw PlatformError("Supply width, height and hiDPI.", status: 400)
                }
                try await displays.setVirtual(width: width, height: height, hiDPI: hiDPI)
                displayError = nil
                guard let id = displays.resolve("virtual"), let row = displays.row(id) else {
                    throw PlatformError("The virtual display is unavailable.", status: 500)
                }
                response = row
            case ("POST", let p) where p.hasPrefix("/api/displays/") && p.hasSuffix("/mode")
                    && p.split(separator: "/").count == 4 && String(p.split(separator: "/")[2]) == PlatformDisplays.sessionDisplayID
                    && displays.resolve("virtual") == nil:
                // The viewer matches the session display to its own screen before it exists.
                let mode = try JSONObject.decode(req.body)
                guard let width = try JSONObject.optInt(mode, "width"),
                      let height = try JSONObject.optInt(mode, "height"),
                      let hiDPI = try JSONObject.optBool(mode, "hiDPI") else {
                    throw PlatformError("Supply width, height and hiDPI.", status: 400)
                }
                try displays.setSessionSize(width: width, height: height, hiDPI: hiDPI)
                response = displays.sessionRow()
            case ("POST", let p) where p.hasPrefix("/api/displays/") && p.hasSuffix("/mode"):
                let path = p.split(separator: "/")
                guard path.count == 4, let id = displays.resolve(String(path[2])) else {
                    throw PlatformError("This display is unavailable.", status: 404)
                }
                let mode = try JSONObject.decode(req.body)
                if try JSONObject.optBool(mode, "restore") == true {
                    try await displays.restoreMode(id)
                } else if let width = try JSONObject.optInt(mode, "width"),
                          let height = try JSONObject.optInt(mode, "height"),
                          let hiDPI = try JSONObject.optBool(mode, "hiDPI") {
                    try await displays.match(id, width: width, height: height, hiDPI: hiDPI)
                } else {
                    throw PlatformError("Supply width, height and hiDPI, or request restore.", status: 400)
                }
                await media.refreshDisplayGeometry(displayID: id)
                guard let row = displays.row(id) else { throw PlatformError("This display is unavailable.", status: 404) }
                response = row
            case ("DELETE", let p) where p.hasPrefix("/api/displays/"):
                let id = String(p.dropFirst("/api/displays/".count))
                guard displays.list().contains(where: { $0["isVirtual"] as? Bool == true && $0["id"] as? String == id }) else {
                    throw PlatformError("Virtual display not found.", status: 404)
                }
                try displays.removeVirtual()
                response = [:] as [String: String]
            default:
                throw PlatformError("Unknown endpoint.", status: 404)
            }
            return try .json(response)
        } catch is ReverseControlActive {
            return .error("Another device is already controlling this host.", status: 409, code: "reverse-control")
        } catch let error as PlatformError {
            return .error(error.localizedDescription, status: error.status)
        } catch {
            return .error(error.localizedDescription, status: 500)
        }
    }

    private func wakeablePeersPayload(localLANs: [LANInterface]) -> [[String: Any]] {
        guard !localLANs.isEmpty else { return [] }
        let cached = WakeOnLAN.loadCachedPeers()
        guard !cached.isEmpty else { return [] }
        let peersByID = Dictionary(uniqueKeysWithValues: (access?.peers ?? []).map { ($0.ID, $0) })
        return cached.values
            .compactMap { entry -> [String: Any]? in
                let node = peersByID[entry.id]
                guard node?.Online != true else { return nil }
                guard let matched = entry.lan.first(where: {
                    WakeOnLAN.matchesSubnet(interfaces: localLANs, subnet: $0.subnet, ip: $0.ip)
                }) else { return nil }
                var item: [String: Any] = [
                    "id": entry.id,
                    "name": entry.name,
                    "mac": matched.mac,
                    "broadcast": matched.broadcast,
                    "subnet": matched.subnet
                ]
                if let dt = entry.deviceType, !dt.isEmpty { item["deviceType"] = dt }
                if let rawLastSeen = node?.LastSeen, PeerDiscovery.parseRFC3339(rawLastSeen) != nil {
                    item["lastSeen"] = rawLastSeen
                }
                return item
            }
            .insertionSorted {
                let lhs = ($0["name"] as? String) ?? ""
                let rhs = ($1["name"] as? String) ?? ""
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
    }
}
