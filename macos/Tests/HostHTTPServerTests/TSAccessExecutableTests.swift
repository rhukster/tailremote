import Foundation
import XCTest
@testable import TailRemote

final class TSAccessExecutableTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TSAccessExecutableTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testDefaultCandidatePathsIncludesLocalizedAppStoreBundleInOrder() {
        XCTAssertEqual(TSAccess.defaultCandidatePaths, [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/Applications/Tailscale.localized/Tailscale.app/Contents/MacOS/Tailscale",
            "/opt/homebrew/bin/tailscale",
            "/usr/local/bin/tailscale"
        ])
    }

    func testResolveExecutableFindsLocalizedBundleWhenSoleCandidate() throws {
        let localizedExecutable = tempDir
            .appendingPathComponent("Applications/Tailscale.localized/Tailscale.app/Contents/MacOS/Tailscale")
        try FileManager.default.createDirectory(
            at: localizedExecutable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let script = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
            echo "1.106.4"
            exit 0
        fi
        if [ "$1" = "status" ] && [ "$2" = "--json" ]; then
            cat <<'JSON'
        {"BackendState":"Running","TUN":true,"Self":{"ID":"self-1","HostName":"mac","DNSName":"mac.tailnet.ts.net.","OS":"macOS","TailscaleIPs":["100.64.0.1"],"Online":true},"CertDomains":["mac.tailnet.ts.net"],"Peer":{}}
        JSON
            exit 0
        fi
        if [ "$1" = "serve" ] && [ "$2" = "status" ] && [ "$3" = "--json" ]; then
            cat <<'JSON'
        {"TCP":{"\(TSAccess.remotePort)":{"HTTPS":true}},"Web":{"mac.tailnet.ts.net:\(TSAccess.remotePort)":{"Handlers":{"/":{"Proxy":"\(TSAccess.localURL.absoluteString)"}}}}}
        JSON
            exit 0
        fi
        exit 1
        """
        try Data(script.utf8).write(to: localizedExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: localizedExecutable.path)

        let candidates = [
            tempDir.appendingPathComponent("Applications/Tailscale.app/Contents/MacOS/Tailscale").path,
            localizedExecutable.path,
            tempDir.appendingPathComponent("opt/homebrew/bin/tailscale").path,
            tempDir.appendingPathComponent("usr/local/bin/tailscale").path
        ]

        let resolved = try TSAccess.resolveExecutable(candidates: candidates)
        XCTAssertEqual(resolved, localizedExecutable.path)

        let access = try TSAccess.configure(cli: resolved)
        XCTAssertEqual(access.url.absoluteString, "https://mac.tailnet.ts.net:\(TSAccess.remotePort)")
        XCTAssertEqual(access.addresses, ["100.64.0.1"])
    }
}
