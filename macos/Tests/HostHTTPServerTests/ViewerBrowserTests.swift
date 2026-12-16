import Foundation
import XCTest
@testable import TailRemote

final class ViewerBrowserTests: XCTestCase {
    private let testURL = URL(string: "https://peer.tailnet.ts.net:7443")!

    private func appURL(_ name: String) -> URL {
        URL(fileURLWithPath: "/Applications/\(name).app")
    }

    private func resolve(
        defaultBundleID: String?,
        installed: [String: URL]
    ) -> (appURL: URL, bundleID: String)? {
        let defaultURL = defaultBundleID.map { appURL("Default-\($0)") }
        var urlToID: [URL: String] = [:]
        for (bid, url) in installed {
            urlToID[url] = bid
        }
        if let defaultURL, let defaultBundleID {
            urlToID[defaultURL] = defaultBundleID
        }
        return AppDelegate.resolveViewerAppModeTarget(
            for: testURL,
            appURLForBundleID: { installed[$0] },
            defaultAppURL: { _ in defaultURL },
            bundleIDForAppURL: { urlToID[$0] }
        )
    }

    func testRecognizedDefaultBrowserWinsOverInstalledChrome() {
        let installed: [String: URL] = [
            "com.google.Chrome": appURL("Google Chrome"),
            "com.microsoft.edgemac": appURL("Microsoft Edge"),
            "com.brave.Browser": appURL("Brave Browser"),
            "org.chromium.Chromium": appURL("Chromium"),
            "net.imput.helium": appURL("Helium"),
            "com.vivaldi.Vivaldi": appURL("Vivaldi")
        ]

        let recognizedDefaults = [
            "net.imput.helium",
            "com.vivaldi.Vivaldi",
            "com.vivaldi.Vivaldi.snapshot",
            "com.microsoft.edgemac",
            "com.microsoft.edgemac.Beta",
            "com.brave.Browser",
            "com.brave.Browser.nightly",
            "org.chromium.Chromium",
            "com.google.Chrome.beta",
            "NET.IMPUT.HELIUM"
        ]

        for bid in recognizedDefaults {
            let target = resolve(defaultBundleID: bid, installed: installed)
            XCTAssertEqual(target?.bundleID, bid, "Expected default browser \(bid) to win over Chrome")
        }
    }

    func testUnrecognizedDefaultsFallBackInPriorityOrder() {
        let excludedDefaults = [
            "com.apple.Safari",
            "org.mozilla.firefox",
            "com.operasoftware.Opera",
            "com.operasoftware.OperaGX",
            "company.thebrowser.Browser",
            "company.thebrowser.dia",
            "app.zen-browser.zen"
        ]

        let allInstalled: [String: URL] = [
            "com.google.Chrome": appURL("Google Chrome"),
            "com.microsoft.edgemac": appURL("Microsoft Edge"),
            "com.brave.Browser": appURL("Brave Browser"),
            "org.chromium.Chromium": appURL("Chromium"),
            "net.imput.helium": appURL("Helium"),
            "com.vivaldi.Vivaldi": appURL("Vivaldi")
        ]

        for bid in excludedDefaults {
            let target = resolve(defaultBundleID: bid, installed: allInstalled)
            XCTAssertEqual(target?.bundleID, "com.google.Chrome", "Expected excluded default \(bid) to fall back to Chrome")
        }

        let orderedFallbacks: [(String, URL)] = [
            ("com.google.Chrome", appURL("Google Chrome")),
            ("com.microsoft.edgemac", appURL("Microsoft Edge")),
            ("com.brave.Browser", appURL("Brave Browser")),
            ("org.chromium.Chromium", appURL("Chromium")),
            ("net.imput.helium", appURL("Helium")),
            ("com.vivaldi.Vivaldi", appURL("Vivaldi"))
        ]

        for startIndex in orderedFallbacks.indices {
            let subset = Dictionary(uniqueKeysWithValues: orderedFallbacks[startIndex...])
            let target = resolve(defaultBundleID: "com.apple.Safari", installed: subset)
            XCTAssertEqual(target?.bundleID, orderedFallbacks[startIndex].0)
        }
    }

    func testNoRecognizedBrowserInstalledReturnsNil() {
        let target = resolve(defaultBundleID: "com.apple.Safari", installed: [:])
        XCTAssertNil(target)

        let excludedTarget = resolve(defaultBundleID: "company.thebrowser.Browser", installed: [:])
        XCTAssertNil(excludedTarget)
    }
}
