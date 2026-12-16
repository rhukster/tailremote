#if !TAILREMOTE_RELEASE_APP || TAILREMOTE_UI_TEST
import AppKit
import Foundation

@MainActor
enum UITestHarness {
    static func isEnabled(_ args: [String]) -> Bool {
        args.contains("--ui-smoke") || args.contains("--ui-fuzz")
    }

    private static func log(_ msg: String) {
        fputs(msg, stdout)
        fputs("\n", stdout)
        fflush(stdout)
    }

    private static func fail(_ msg: String) -> Never {
        fputs("[ui-test] FAIL: ", stderr)
        fputs(msg, stderr)
        fputs("\n", stderr)
        fflush(stderr)
        exit(1)
    }

    private static func check(_ ok: Bool, _ msg: String) {
        if !ok { fail(msg) }
    }

    private static func pump(_ sec: TimeInterval) {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: sec))
    }

    private static func nextRand(_ s: inout UInt64) -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    private static func resize(_ win: HubWindow, height raw: CGFloat) {
        let clamped = min(max(raw, HubTheme.minHeight), HubTheme.maxManualHeight)
        let size = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: HubTheme.windowWidth, height: clamped)).size
        var f = win.frame
        f.origin.y += f.size.height - size.height
        f.size = size
        win.setFrame(f, display: true, animate: false)
        win.layoutIfNeeded()
        win.displayIfNeeded()
    }

    private static func checkInvariants(_ win: HubWindow, _ tag: String) {
        check(win.contentView != nil, tag)
        let cs = win.contentRect(forFrameRect: win.frame).size
        check(cs.width >= HubTheme.windowWidth - 1 && cs.width <= HubTheme.windowWidth + 1, tag)
        check(cs.height >= HubTheme.minHeight - 1 && cs.height <= HubTheme.maxManualHeight + 1, tag)
    }

    private static func makePeers() -> [DesktopPeer] {
        [
            DesktopPeer(id: "p1", name: "Studio Mac", available: true, latencyMs: 12, networkPath: "direct", deviceType: "desktop"),
            DesktopPeer(id: "p2", name: "Workstation", available: true, latencyMs: 95, networkPath: "relay:tok", viewing: true, deviceType: "desktop"),
            DesktopPeer(id: "p3", name: "Living Room", available: false, deviceType: "desktop",
                        lan: [LANInterface(name: "en0", mac: "AA:BB:CC:DD:EE:FF", ip: "192.168.1.50", broadcast: "192.168.1.255", subnet: "192.168.1.0/24")],
                        lastSeen: Date().addingTimeInterval(-7200)),
            DesktopPeer(id: "p5", name: "Office iMac", available: false, deviceType: "desktop",
                        lastSeen: Date().addingTimeInterval(-900)),
            DesktopPeer(id: "p4", name: "Laptop", available: true, latencyMs: 40, networkPath: "direct", deviceType: "laptop")
        ]
    }

    private static func makeIfaces() -> [DirectNetworkInterface] {
        [
            DirectNetworkInterface(name: "en0", address: "192.168.1.10", label: "Wi-Fi · 192.168.1.10"),
            DirectNetworkInterface(name: "en1", address: "10.0.0.5", label: "Ethernet · 10.0.0.5")
        ]
    }

    static func run(delegate: AppDelegate, args: [String]) {
        let savedLang = AppLanguage.shared.overrideCode

        if args.contains("--ui-smoke") {
            runSmoke(delegate)
        }
        if args.contains("--ui-fuzz") {
            var seed: UInt64 = 0x5441494C52454D31
            var steps = 240
            if let i = args.firstIndex(of: "--seed"), i + 1 < args.count, let v = UInt64(args[i + 1]) { seed = v }
            if let i = args.firstIndex(of: "--steps"), i + 1 < args.count, let v = Int(args[i + 1]), v > 0 { steps = v }
            runFuzz(delegate, seed: seed, steps: steps)
        }

        AppLanguage.shared.overrideCode = savedLang
        log("[ui-test] terminating cleanly")
        NSApp.terminate(nil)
    }

    private static func runSmoke(_ delegate: AppDelegate) {
        log("[ui-smoke] start")
        pump(0.03)

        guard let ctrl = delegate.mainWindow,
              let win = ctrl.window,
              let vc = win.contentViewController as? HubViewController else {
            fail("smoke-init")
        }
        let model = ctrl.model
        let peers = makePeers()
        let ifaces = makeIfaces()

        check(win.isVisible, "smoke-visible")
        checkInvariants(win, "smoke-initial")

        guard let menu = delegate.statusItem?.menu else { fail("smoke-menu") }
        delegate.menuNeedsUpdate(menu)
        check(menu.items.count >= 5, "smoke-menu-items")

        for h: CGFloat in [HubTheme.minHeight, 520, HubTheme.maxManualHeight, 300, 820] {
            resize(win, height: h)
            checkInvariants(win, "smoke-resize")
        }

        model.performBatch {
            model.screenRecording = false
            model.accessibility = false
        }
        win.layoutIfNeeded()
        check(!vc.permissionsBanner.view.isHidden && vc.shareCard.isHidden, "smoke-perms")

        model.performBatch {
            model.screenRecording = true
            model.accessibility = true
            model.remoteURL = "https://smoke-mac.ts.net:7443"
            model.networkError = nil
            model.directEnabled = true
            model.directToken = "0123456789abcdef0123456789abcdef"
            model.directInterfaces = ifaces
            model.selectedDirectAddress = ifaces[0].address
            model.peers = peers
        }
        win.layoutIfNeeded()
        check(vc.permissionsBanner.view.isHidden && !vc.shareCard.isHidden, "smoke-share")
        check(!vc.peersCard.isHidden && vc.emptyCard.isHidden, "smoke-peers")

        check(vc.directTabBtn.control.accessibilityPerformPress(), "smoke-tab-direct")
        win.layoutIfNeeded()
        check(model.shareTab == .direct && !vc.directCard.view.isHidden, "smoke-tab-direct-state")

        check(vc.directCard.portPill.accessibilityPerformPress(), "smoke-popover-open")
        pump(0.02)
        check(vc.directCard.portPill.accessibilityPerformPress(), "smoke-popover-close")

        model.performBatch {
            model.directEnabled = false
            model.directError = "Port in use"
        }
        win.layoutIfNeeded()
        check(!vc.directCard.portPill.isHidden, "smoke-disabled-port-visible")
        check(vc.directCard.portPill.accessibilityPerformPress(), "smoke-disabled-popover-open")
        pump(0.02)
        check(vc.directCard.portPill.accessibilityPerformPress(), "smoke-disabled-popover-close")

        check(vc.tailscaleTabBtn.control.accessibilityPerformPress(), "smoke-tab-ts")
        win.layoutIfNeeded()
        check(model.shareTab == .tailscale && !vc.tailscaleCard.view.isHidden, "smoke-tab-ts-state")

        win.appearance = NSAppearance(named: .darkAqua)
        win.layoutIfNeeded()
        win.appearance = NSAppearance(named: .aqua)
        win.layoutIfNeeded()

        for code in ["ja", "zh-Hans", "de", "en"] {
            AppLanguage.shared.overrideCode = code
            win.layoutIfNeeded()
            checkInvariants(win, "smoke-lang")
        }

        win.close()
        pump(0.03)
        check(!win.isVisible, "smoke-closed")

        _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        pump(0.03)
        check(win.isVisible, "smoke-reopen")
        checkInvariants(win, "smoke-reopen-bounds")

        log("[ui-smoke] PASS")
    }

    private static func runFuzz(_ delegate: AppDelegate, seed: UInt64, steps: Int) {
        log("[ui-fuzz] seed=\(seed) steps=\(steps)")
        pump(0.02)

        guard let ctrl = delegate.mainWindow,
              let win = ctrl.window,
              let vc = win.contentViewController as? HubViewController else {
            fail("fuzz-init")
        }
        let model = ctrl.model
        let peers = makePeers()
        let ifaces = makeIfaces()
        let langs = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es", "pt"]
        var state = seed
        var isOpen = win.isVisible
        var popoverOpen = false

        for step in 0..<steps {
            let op = Int(nextRand(&state) % 11)
            switch op {
            case 0:
                if isOpen {
                    if popoverOpen { vc.directCard.togglePortPopover(); popoverOpen = false }
                    win.close()
                    isOpen = false
                } else {
                    delegate.showMainWindow(refreshPeers: false)
                    isOpen = true
                }
            case 1:
                if !isOpen { delegate.showMainWindow(refreshPeers: false); isOpen = true }
                resize(win, height: CGFloat(280 + Int(nextRand(&state) % 500)))
            case 2:
                let ready = (nextRand(&state) % 3) != 0
                model.performBatch { model.screenRecording = ready; model.accessibility = ready }
                if !ready { popoverOpen = false }
            case 3:
                if isOpen && model.screenRecording && model.accessibility {
                    let toTailscale = (nextRand(&state) & 1) == 0
                    let btn = toTailscale ? vc.tailscaleTabBtn.control : vc.directTabBtn.control
                    _ = btn.accessibilityPerformPress()
                    if toTailscale { popoverOpen = false }
                }
            case 4:
                let on = (nextRand(&state) & 1) == 1
                let noIf = (nextRand(&state) % 3) == 0
                let hasErr = (nextRand(&state) % 4) == 0
                model.performBatch {
                    model.directEnabled = on
                    model.directToken = on ? "fedcba9876543210fedcba9876543210" : ""
                    model.directInterfaces = noIf ? [] : ifaces
                    model.directError = hasErr ? "Port in use" : nil
                }
            case 5:
                if isOpen && model.screenRecording && model.accessibility && model.shareTab == .direct {
                    vc.directCard.togglePortPopover()
                    popoverOpen.toggle()
                }
            case 6:
                let count = Int(nextRand(&state) % UInt64(peers.count + 1))
                let hasErr = count == 0 && (nextRand(&state) & 1) == 0
                let disc = count == 0 && (nextRand(&state) & 1) == 0
                model.performBatch {
                    model.peers = Array(peers.prefix(count))
                    model.discoveryError = hasErr ? "Disconnected" : nil
                    model.discovering = disc
                }
            case 7:
                let online = (nextRand(&state) & 1) == 1
                let conns = online ? Int(nextRand(&state) % 3) : 0
                model.performBatch {
                    model.remoteURL = online ? "https://fuzz.ts.net:7443" : nil
                    model.networkError = online ? nil : "HTTPS required"
                    model.connections = conns
                }
            case 8:
                AppLanguage.shared.overrideCode = langs[Int(nextRand(&state) % UInt64(langs.count))]
            case 9:
                win.appearance = NSAppearance(named: (nextRand(&state) & 1) == 0 ? .darkAqua : .aqua)
            default:
                if let menu = delegate.statusItem?.menu { delegate.menuNeedsUpdate(menu) }
            }

            if isOpen {
                win.layoutIfNeeded()
                checkInvariants(win, "fuzz-step")
            }
            if step & 15 == 0 { pump(0.002) }
        }

        if popoverOpen { vc.directCard.togglePortPopover() }
        if !isOpen { delegate.showMainWindow(refreshPeers: false) }
        win.layoutIfNeeded()
        checkInvariants(win, "fuzz-final")
        log("[ui-fuzz] PASS seed=\(seed) steps=\(steps)")
    }
}
#endif
