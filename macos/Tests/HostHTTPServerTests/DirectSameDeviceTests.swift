import Darwin
import Foundation
import XCTest
@testable import TailRemote

final class DirectSameDeviceTests: XCTestCase {
    private var root: URL!
    private var server: HostHTTPServer?
    private var runTask: Task<Void, Error>?

    override func tearDown() async throws {
        if let server { await server.stop() }
        runTask?.cancel()
        server = nil
        runTask = nil
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        try await super.tearDown()
    }

    private func unusedPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        XCTAssertEqual(got, 0)
        return UInt16(bigEndian: addr.sin_port)
    }

    private func request(
        _ path: String,
        method: String = "GET",
        host: String = "127.0.0.1",
        headers: [String: String] = [:],
        body: Data = Data(),
        on port: UInt16
    ) throws -> WireResponse {
        let client = try TCPClient(host: host, port: port)
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host):\(port)", "Connection: close"]
        for (k, v) in headers { lines.append("\(k): \(v)") }
        if !body.isEmpty { lines.append("Content-Length: \(body.count)") }
        try client.write(lines.joined(separator: "\r\n") + "\r\n\r\n")
        if !body.isEmpty { try client.write(body) }
        return try client.response()
    }

    private func parseJSON(_ data: Data) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: Any])
    }

    func testPurePeerAddressMatching() {
        let loIndex = if_nametoindex("lo0")
        let loKAME = String(format: "fe80:%04x::1", loIndex)
        let localAddrs = [
            "192.168.1.10",
            "169.254.10.20",
            "198.18.0.1",
            "fd7a:115c:a1e0::1",
            loKAME,
            "fe80::200%en0"
        ]

        // Loopback variants always match even without local interface entries.
        for ip in [
            "127.0.0.1", "127.0.0.2", "127.255.255.254", "127.0.0.1%lo0",
            "::1", "::1%lo0", "[::1]", "0:0:0:0:0:0:0:1",
            "::ffff:127.0.0.1", "::ffff:127.0.0.2", "::ffff:7f00:1", "::FFFF:127.0.0.1%lo0"
        ] {
            XCTAssertTrue(DirectNetwork.isLocalPeerIP(ip, localAddresses: []), "loopback \(ip) should match")
        }

        // Local interface matches (IPv4, IPv4-mapped IPv6, IPv6 ULA, same-zone link-local & KAME scope).
        for ip in [
            "192.168.1.10", "192.168.1.10%en0", "169.254.10.20", "198.18.0.1",
            "::ffff:192.168.1.10", "::ffff:c0a8:10a", "[::ffff:192.168.1.10]",
            "FD7A:115C:A1E0:0:0:0:0:1",
            "fe80::1%lo0", "[fe80::1%lo0]", "fe80::1%\(loIndex)",
            "fe80::200%en0", "[fe80::200%EN0]"
        ] {
            XCTAssertTrue(DirectNetwork.isLocalPeerIP(ip, localAddresses: localAddrs), "local \(ip) should match")
        }

        // Cross-interface link-local, remote, or malformed addresses never match.
        for ip: String? in [
            "192.168.1.99", "::ffff:192.168.1.99", "10.0.0.42", "203.0.113.5",
            "fe80::1%en0", "[fe80::1%en0]", "fe80::1",
            "fe80::200%en1", "fe80::200", "fe80::2%en0",
            "fd7a:115c:a1e0::2", nil, "", "unknown", "not-an-ip",
            "[::1", "fe80::1%", "127.0.0.1\0foo"
        ] {
            XCTAssertFalse(DirectNetwork.isLocalPeerIP(ip, localAddresses: localAddrs), "remote/invalid \(String(describing: ip)) must not match")
        }
    }

    private func liveNonLoopbackIPv6Addresses() -> [String] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }
        var out: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &hostBuffer, socklen_t(hostBuffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if ip == "::1" || ip.hasPrefix("::1%") { continue }
            if !out.contains(ip) { out.append(ip) }
        }
        return out
    }

    func testLiveInterfaceClassification() {
        for ip in ["127.0.0.1", "::1", "::ffff:127.0.0.1"] {
            XCTAssertTrue(DirectNetwork.isLocalPeerIP(ip), "\(ip) should be local")
        }
        for iface in DirectNetwork.interfaces() {
            XCTAssertTrue(DirectNetwork.isLocalPeerIP(iface.address), "\(iface.address) should be local")
            XCTAssertTrue(DirectNetwork.isLocalPeerIP("::ffff:\(iface.address)"), "::ffff:\(iface.address) should be local")
        }

        let liveV6 = liveNonLoopbackIPv6Addresses()
        XCTAssertFalse(liveV6.isEmpty, "host should expose at least one non-loopback IPv6 interface address (e.g. fe80::1%lo0)")
        for ip in liveV6 {
            XCTAssertTrue(DirectNetwork.isLocalPeerIP(ip), "live IPv6 \(ip) should be local")
        }

        // Cross-interface link-local peer must not match host's fe80::1%lo0.
        XCTAssertFalse(DirectNetwork.isLocalPeerIP("fe80::1%nonexistent0"))
        if !liveV6.contains("fe80::1%en0") {
            XCTAssertFalse(DirectNetwork.isLocalPeerIP("fe80::1%en0"))
        }

        XCTAssertFalse(DirectNetwork.isLocalPeerIP("203.0.113.5"))
        XCTAssertFalse(DirectNetwork.isLocalPeerIP("2001:db8::1"))
    }

    @MainActor
    func testHostControllerStatusAndOfferSameDeviceRules() async throws {
        let host = HostController()
        let token = "A3K9M7"
        host.directConfig = DirectNetworkConfig(enabled: true, port: 7444, token: token)
        host.access = TSAccess(url: URL(string: "https://mac.ts.net:7443")!, addresses: ["100.64.0.10"], peers: [])

        var selfIPs = ["127.0.0.1", "::1", "::ffff:127.0.0.1"]
        selfIPs.append(contentsOf: DirectNetwork.interfaces().map(\.address))

        for ip in selfIPs {
            let statusResp = await host.handle(HostRequest(
                method: "GET", path: "/api/status", body: Data(),
                local: false, direct: true, directToken: token,
                clientIP: ip, hostHeader: "\(ip):7444"
            ))
            XCTAssertEqual(statusResp.status, 200)
            let statusJSON = try parseJSON(statusResp.body)
            XCTAssertEqual(statusJSON["sameDevice"] as? Bool, true, "sameDevice should be true for \(ip)")
            XCTAssertEqual(statusJSON["localSettings"] as? Bool, false)
            let directObj = try XCTUnwrap(statusJSON["direct"] as? [String: Any])
            XCTAssertNil(directObj["token"])

            let offerResp = await host.handle(HostRequest(
                method: "POST", path: "/api/offer", body: Data("{}".utf8),
                local: false, direct: true, directToken: token,
                clientIP: ip, hostHeader: "\(ip):7444"
            ))
            XCTAssertEqual(offerResp.status, 409, "self offer from \(ip) must return 409")
            let offerJSON = try parseJSON(offerResp.body)
            XCTAssertTrue((offerJSON["error"] as? String)?.contains("own Mac") == true)
            XCTAssertEqual(host.media.sessionCount, 0)
            XCTAssertNil(host.media.lastSessionError)
        }

        // Auth check (401) runs before same-device (409).
        let badTokenResp = await host.handle(HostRequest(
            method: "POST", path: "/api/offer", body: Data("{}".utf8),
            local: false, direct: true, directToken: "WRONG1",
            clientIP: "127.0.0.1", hostHeader: "127.0.0.1:7444"
        ))
        XCTAssertEqual(badTokenResp.status, 401)

        // Remote Direct peer sees sameDevice == false and gets past the 409 guard to payload validation (400).
        let remoteStatus = await host.handle(HostRequest(
            method: "GET", path: "/api/status", body: Data(),
            local: false, direct: true, directToken: token,
            clientIP: "203.0.113.5", hostHeader: "192.168.1.10:7444"
        ))
        XCTAssertEqual(remoteStatus.status, 200)
        let remoteStatusJSON = try parseJSON(remoteStatus.body)
        XCTAssertEqual(remoteStatusJSON["sameDevice"] as? Bool, false)
        XCTAssertEqual(remoteStatusJSON["localSettings"] as? Bool, false)

        let remoteOffer = await host.handle(HostRequest(
            method: "POST", path: "/api/offer", body: Data("{}".utf8),
            local: false, direct: true, directToken: token,
            clientIP: "203.0.113.5", hostHeader: "192.168.1.10:7444"
        ))
        XCTAssertEqual(remoteOffer.status, 400)

        // Tailscale requests retain self-vs-remote classification.
        let tsSelf = await host.handle(HostRequest(
            method: "GET", path: "/api/status", body: Data(),
            local: false, direct: false, directToken: nil,
            clientIP: "100.64.0.10", hostHeader: "mac.ts.net:7443"
        ))
        XCTAssertEqual(try parseJSON(tsSelf.body)["sameDevice"] as? Bool, true)

        let tsRemote = await host.handle(HostRequest(
            method: "GET", path: "/api/status", body: Data(),
            local: false, direct: false, directToken: nil,
            clientIP: "100.64.0.99", hostHeader: "mac.ts.net:7443"
        ))
        XCTAssertEqual(try parseJSON(tsRemote.body)["sameDevice"] as? Bool, false)
    }

    func testTCPDirectServerIgnoresSpoofedForwardingHeaders() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TailRemote-same-device-\(UUID())")
        let webRoot = root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: webRoot, withIntermediateDirectories: true)
        try Data("<!doctype html><html><head></head><body><script></script></body></html>".utf8)
            .write(to: webRoot.appendingPathComponent("index.html"))

        let directPort = try unusedPort()
        let token = "A3K9M7"
        let host = await MainActor.run { () -> HostController in
            let controller = HostController()
            controller.directConfig = DirectNetworkConfig(enabled: true, port: directPort, token: token)
            return controller
        }

        let srv = HostHTTPServer(
            webRoot: webRoot,
            port: 0,
            handler: { req in await host.handle(req) },
            createUpload: { _, _, _, _, _, _ in throw PlatformError("unused", status: 500) },
            downloadLookup: { _ in nil }
        )
        server = srv
        runTask = Task { try await srv.run() }
        try await srv.waitUntilListening()
        try await srv.configureDirect(DirectNetworkConfig(enabled: true, port: directPort, token: token))

        var targets = ["127.0.0.1"]
        if let lanIP = DirectNetwork.interfaces().first?.address {
            targets.append(lanIP)
        }

        let spoofHeaders = [
            "X-Forwarded-For": "203.0.113.5",
            "X-Real-IP": "203.0.113.5",
            "Forwarded": "for=203.0.113.5"
        ]

        for targetHost in targets {
            let page = try request("/?token=\(token)", host: targetHost, headers: spoofHeaders, on: directPort)
            XCTAssertEqual(page.status, 200)
            let html = String(decoding: page.body, as: UTF8.self)
            XCTAssertTrue(html.contains("\"sameDevice\":true"), "initial status HTML on \(targetHost) should set sameDevice:true")

            var authHeaders = spoofHeaders
            authHeaders["Cookie"] = "tr_direct=\(token)"
            let statusResp = try request("/api/status", host: targetHost, headers: authHeaders, on: directPort)
            XCTAssertEqual(statusResp.status, 200)
            let statusJSON = try parseJSON(statusResp.body)
            XCTAssertEqual(statusJSON["sameDevice"] as? Bool, true)
            XCTAssertEqual(statusJSON["localSettings"] as? Bool, false)

            authHeaders["Origin"] = "http://\(targetHost):\(directPort)"
            let offerResp = try request(
                "/api/offer",
                method: "POST",
                host: targetHost,
                headers: authHeaders,
                body: Data("{}".utf8),
                on: directPort
            )
            XCTAssertEqual(offerResp.status, 409, "direct offer over TCP on \(targetHost) must return 409")
        }

        let sessionCount = await MainActor.run { host.media.sessionCount }
        XCTAssertEqual(sessionCount, 0)
    }
}
