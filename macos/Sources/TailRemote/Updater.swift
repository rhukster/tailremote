import AppKit
import CommonCrypto
import Foundation

struct UpdateManifest: Sendable {
    struct PlatformAsset: Sendable {
        let version: String?
        let urls: [String]?
        let url: String?
        let sha256: String

        init?(dictionary dict: [String: Any]) {
            guard let sha256 = dict["sha256"] as? String else { return nil }
            let rawVersion = (dict["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.version = rawVersion?.isEmpty == false ? rawVersion : nil
            self.urls = dict["urls"] as? [String]
            self.url = dict["url"] as? String
            self.sha256 = sha256
        }

        var resolvedURLs: [URL] {
            let raw = (urls?.isEmpty == false ? urls! : (url.map { [$0] } ?? []))
            return raw.compactMap { URL(string: $0) }
        }
    }

    let version: String?
    let notes: String?
    let notesI18n: [String: String]?
    let platforms: [String: PlatformAsset]

    init(data: Data) throws {
        let dict = try JSONObject.decode(data)
        let rawVersion = (dict["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let topVersion = rawVersion?.isEmpty == false ? rawVersion : nil
        guard let rawPlatforms = dict["platforms"] as? [String: Any] else {
            throw NSError(domain: "TailRemoteUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid update manifest."
            ])
        }
        var parsedPlatforms: [String: PlatformAsset] = [:]
        for (k, v) in rawPlatforms {
            if let obj = v as? [String: Any], let asset = PlatformAsset(dictionary: obj) { parsedPlatforms[k] = asset }
        }
        guard topVersion != nil || parsedPlatforms.values.contains(where: { $0.version != nil }) else {
            throw NSError(domain: "TailRemoteUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid update manifest."
            ])
        }
        self.version = topVersion
        self.notes = dict["notes"] as? String
        self.notesI18n = dict["notesI18n"] as? [String: String]
        self.platforms = parsedPlatforms
    }

    func localizedNotes(for langCode: String) -> String {
        if let localized = notesI18n?[langCode], !localized.isEmpty {
            return localized
        }
        return notes ?? ""
    }

    func assetForCurrentMac() -> PlatformAsset? {
        #if arch(arm64)
        return platforms["macos-arm64"] ?? platforms["macos"]
        #else
        return platforms["macos-x86_64"] ?? platforms["macos"]
        #endif
    }
}

struct UpdateRelease: Equatable, Sendable {
    let version: String
    let notes: String
    let urls: [URL]
    let sha256: String
}

enum SemVer {
    static func parse(_ raw: String) -> [Int] {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^v", with: "", options: .regularExpression)
            .split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        return cleaned.split(separator: ".").map { Int($0) ?? 0 }
    }

    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = parse(remote)
        let l = parse(local)
        let count = max(r.count, l.count)
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}

@MainActor
final class AppUpdater {
    static let shared = AppUpdater()
    static let didChangeNotification = Notification.Name("TailRemoteAppUpdaterDidChange")

    /// Fork builds update from the fork's own GitHub releases (`fork-release.sh` publishes `latest.json`
    /// there). The Team ID check in `extractAndVerifyApp` means only fork-signed builds ever install.
    static let isForkBuild = true
    static let manifestURL = isForkBuild
        ? URL(string: "https://github.com/rhukster/tailremote/releases/latest/download/latest.json")!
        : URL(string: "https://updates.tailremote.com/latest.json")!

    enum State: Equatable {
        case idle
        case checking
        case available(UpdateRelease)
        case downloading(version: String, progress: Double)
        case verifying
        case installing
        case error(String)
    }

    var state: State = .idle {
        didSet {
            onStateChanged?(remoteStatusPayload())
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
    var onStateChanged: (([String: Any]) -> Void)?
    private(set) var lastAvailableRelease: UpdateRelease?

    func remoteStatusPayload() -> [String: Any] {
        var payload: [String: Any] = ["current": currentVersion]
        switch state {
        case .idle, .checking: payload["state"] = "idle"
        case .available: payload["state"] = "available"
        case .downloading(_, let progress):
            payload["state"] = "downloading"
            payload["progress"] = min(1, max(0, progress))
        case .verifying: payload["state"] = "verifying"
        case .installing: payload["state"] = "installing"
        case .error(let error):
            payload["state"] = "error"
            payload["error"] = error
        }
        if payload["state"] as? String != "idle", let release = lastAvailableRelease {
            payload["available"] = release.version
            if !release.notes.isEmpty { payload["notes"] = release.notes }
        }
        return payload
    }

    @discardableResult
    func installAvailableForRemote() -> Bool {
        switch state {
        case .downloading, .verifying, .installing: return true
        case .available(let release): install(release: release)
        case .error:
            guard lastAvailableRelease != nil else { return false }
            retryInstall()
        default: return false
        }
        return true
    }

    private var periodicTask: Task<Void, Never>?
    private var lastCheckedAt: Date = .distantPast
    private var activeTask: Task<Void, Never>?

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    var availableRelease: UpdateRelease? {
        if case .available(let release) = state { return release }
        return nil
    }

    func startAutomaticChecks() {
        guard periodicTask == nil else { return }
        periodicTask = Task { [weak self] in
            // Delay initial check so startup stays snappy.
            try? await Task.sleep(for: .seconds(6))
            while !Task.isCancelled {
                await self?.checkForUpdates(manual: false)
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    func checkIfStale(minInterval: TimeInterval = 30 * 60) {
        guard Date().timeIntervalSince(lastCheckedAt) >= minInterval else { return }
        Task { [weak self] in
            await self?.checkForUpdates(manual: false)
        }
    }

    @discardableResult
    func checkForUpdates(manual: Bool, showAlerts: Bool = true) async -> String? {
        switch state {
        case .downloading, .verifying, .installing:
            return nil
        default:
            break
        }
        lastCheckedAt = Date()
        if manual {
            state = .checking
        }

        do {
            let manifest = try await fetchManifest()
            switch state {
            case .downloading, .verifying, .installing:
                return nil
            default:
                break
            }
            guard let release = release(from: manifest) else {
                lastAvailableRelease = nil
                state = .idle
                if manual && showAlerts {
                    showInfoAlert(
                        title: AppLanguage.t("update.upToDateTitle"),
                        body: AppLanguage.t("update.upToDateBody", ["version": currentVersion])
                    )
                }
                return nil
            }

            let skipped = SettingsStore.loadSkippedUpdateVersion()
            if !manual && skipped == release.version {
                state = .idle
                return nil
            }

            lastAvailableRelease = release
            state = .available(release)
            return nil
        } catch {
            if manual {
                state = .idle
                if showAlerts {
                    showErrorAlert(
                        title: AppLanguage.t("update.checkFailedTitle"),
                        summary: AppLanguage.t("ai.updateFailed"),
                        rawError: error.localizedDescription,
                        context: "App update check"
                    )
                }
            } else {
                NSLog("TailRemote update check: %@", error.localizedDescription)
            }
            return error.localizedDescription
        }
    }

    func dismissForNow() {
        if case .error = state {
            state = .idle
        }
    }

    func skipVersion(_ version: String) {
        SettingsStore.saveSkippedUpdateVersion(version)
        state = .idle
    }

    func retryInstall() {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return
        default:
            break
        }
        activeTask?.cancel()
        lastCheckedAt = Date()
        state = .checking
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await self.fetchManifest()
                guard !Task.isCancelled else { return }
                guard let release = self.release(from: manifest) else {
                    self.lastAvailableRelease = nil
                    self.state = .idle
                    return
                }
                self.install(release: release)
            } catch is CancellationError {
                return
            } catch {
                self.state = .error(error.localizedDescription)
                NSLog("TailRemote update retry failed: %@", error.localizedDescription)
            }
        }
    }

    @inline(never)
    private func release(from manifest: UpdateManifest) -> UpdateRelease? {
        guard let asset = manifest.assetForCurrentMac(),
              let version = asset.version ?? manifest.version,
              SemVer.isNewer(version, than: currentVersion),
              !asset.resolvedURLs.isEmpty else {
            return nil
        }
        return UpdateRelease(
            version: version,
            notes: manifest.localizedNotes(for: AppLanguage.shared.resolvedCode),
            urls: asset.resolvedURLs,
            sha256: asset.sha256.lowercased()
        )
    }

    func install(release: UpdateRelease) {
        activeTask?.cancel()
        lastAvailableRelease = release
        state = .downloading(version: release.version, progress: 0)
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                self.state = .downloading(version: release.version, progress: 0)
                let zipURL = try await self.downloadWithFallback(urls: release.urls) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(version: release.version, progress: progress)
                    }
                }
                defer { try? FileManager.default.removeItem(at: zipURL) }

                self.state = .verifying
                let staged = try await Task.detached(priority: .userInitiated) {
                    try Self.verifyAndStageUpdate(zipURL: zipURL, expectedHex: release.sha256)
                }.value
                var helperLaunched = false
                defer {
                    if !helperLaunched { try? FileManager.default.removeItem(at: staged.stageDir) }
                }

                try Self.checkInstallWritable()
                self.state = .installing
                try Self.launchSwapHelper(newAppURL: staged.extractedApp, stageDir: staged.stageDir)
                helperLaunched = true
                try await Task.sleep(for: .milliseconds(150))
                NSApp.terminate(nil)
            } catch is CancellationError {
                self.state = .available(release)
            } catch {
                self.state = .error(error.localizedDescription)
                NSLog("TailRemote update install failed: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Alerts

    @inline(never)
    private func showInfoAlert(title: String, body: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = body
        let okButton = alert.addButton(withTitle: AppLanguage.t("update.ok"))
        okButton.keyEquivalent = "\r"
        NonModalAlert.present(alert, tag: "update-info")
    }

    @inline(never)
    private func showErrorAlert(title: String, summary: String, rawError: String, context: String) {
        NonModalAlert.presentError(
            tag: "update-error",
            title: title,
            summary: summary,
            context: context,
            rawError: rawError,
            status: "currentVersion=\(currentVersion), manifestURL=\(Self.manifestURL.absoluteString)"
        )
    }
}

/// Presents an `NSAlert` asynchronously without `runModal()`.
@MainActor
final class NonModalAlert: NSObject {
    private static var active: [NonModalAlert] = []
    private let alert: NSAlert
    private let tag: String?
    private let onButton: ((NSApplication.ModalResponse, NSButton) -> Bool)?
    private let onResponse: (NSApplication.ModalResponse) -> Void
    private var completed = false

    private init(
        alert: NSAlert,
        tag: String?,
        onButton: ((NSApplication.ModalResponse, NSButton) -> Bool)?,
        onResponse: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        self.alert = alert
        self.tag = tag
        self.onButton = onButton
        self.onResponse = onResponse
        super.init()
    }

    @inline(never)
    static func presentError(
        tag: String,
        title: String,
        summary: String,
        context: String,
        rawError: String,
        status: String
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = summary
        let okButton = alert.addButton(withTitle: AppLanguage.t("update.ok"))
        okButton.keyEquivalent = "\r"
        alert.addButton(withTitle: AppLanguage.t("ai.copy"))
        present(alert, tag: tag, onButton: { response, button in
            guard response == .alertSecondButtonReturn else { return false }
            AITroubleshoot.copyPrompt(context: context, error: rawError, status: status)
            alert.informativeText = AppLanguage.t("ai.copied")
            button.title = AppLanguage.t("share.copied")
            button.isEnabled = false
            return true
        })
    }

    static func present(
        _ alert: NSAlert,
        tag: String? = nil,
        onButton: ((NSApplication.ModalResponse, NSButton) -> Bool)? = nil,
        onResponse: @escaping (NSApplication.ModalResponse) -> Void = { _ in }
    ) {
        if let tag, let existing = active.first(where: { $0.tag == tag }) {
            NSApp.activate(ignoringOtherApps: true)
            existing.alert.window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = NonModalAlert(alert: alert, tag: tag, onButton: onButton, onResponse: onResponse)
        active.append(controller)
        alert.layout()
        let responses: [NSApplication.ModalResponse] = [
            .alertFirstButtonReturn,
            .alertSecondButtonReturn,
            .alertThirdButtonReturn,
        ]
        for (index, button) in alert.buttons.enumerated() {
            button.target = controller
            button.action = #selector(buttonClicked(_:))
            button.tag = index < responses.count ? responses[index].rawValue : (1000 + index)
        }
        let window = alert.window
        NotificationCenter.default.addObserver(
            controller,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: window
        )
        window.level = .floating
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        let response = NSApplication.ModalResponse(rawValue: sender.tag)
        if onButton?(response, sender) == true {
            alert.window.layoutIfNeeded()
            return
        }
        finish(response)
    }

    @objc private func windowWillClose(_ notification: Notification) {
        finish(.cancel)
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        guard !completed else { return }
        completed = true
        NotificationCenter.default.removeObserver(self)
        alert.window.close()
        Self.active.removeAll { $0 === self }
        onResponse(response)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

extension AppUpdater {

    // MARK: - Networking & Verification

    private func fetchManifest() async throws -> UpdateManifest {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: Self.manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "TailRemoteUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Update server returned an unexpected response."
            ])
        }
        return try UpdateManifest(data: data)
    }

    private func downloadWithFallback(
        urls: [URL],
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        var lastError: Error = NSError(domain: "TailRemoteUpdater", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "No download URL available."
        ])
        for url in urls {
            do {
                return try await downloadSingle(url: url, onProgress: onProgress)
            } catch {
                NSLog("TailRemote updater: download failed from %@ (%@), trying fallback…",
                      url.absoluteString, error.localizedDescription)
                lastError = error
            }
        }
        throw lastError
    }

    private func downloadSingle(
        url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        final class ProgressState: @unchecked Sendable {
            let lock = NSLock()
            var lastReport = Date.distantPast
            var observation: NSKeyValueObservation?
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 300
        return try await withCheckedThrowingContinuation { continuation in
            let session = URLSession(configuration: config)
            let state = ProgressState()
            let task = session.downloadTask(with: url) { location, response, error in
                state.lock.withLock {
                    state.observation?.invalidate()
                    state.observation = nil
                }
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    continuation.resume(throwing: NSError(domain: "TailRemoteUpdater", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Download failed with HTTP status \(http.statusCode)."
                    ]))
                    return
                }
                guard let location else {
                    continuation.resume(throwing: NSError(domain: "TailRemoteUpdater", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Download did not produce a file."
                    ]))
                    return
                }
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("TailRemote-download-\(UUID().uuidString).zip")
                do {
                    try FileManager.default.moveItem(at: location, to: dest)
                    onProgress(1.0)
                    continuation.resume(returning: dest)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            let obs = task.progress.observe(\.fractionCompleted) { progress, _ in
                guard progress.totalUnitCount > 0 else { return }
                let now = Date()
                let shouldReport = state.lock.withLock { () -> Bool in
                    guard now.timeIntervalSince(state.lastReport) >= 0.12 else { return false }
                    state.lastReport = now
                    return true
                }
                if shouldReport {
                    onProgress(min(1.0, progress.fractionCompleted))
                }
            }
            state.lock.withLock { state.observation = obs }
            task.resume()
            session.finishTasksAndInvalidate()
        }
    }

    @inline(never)
    private nonisolated static func verifyAndStageUpdate(
        zipURL: URL, expectedHex: String
    ) throws -> (stageDir: URL, extractedApp: URL) {
        try verifySHA256(fileURL: zipURL, expectedHex: expectedHex)
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TailRemote-Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        do {
            let extractedApp = try extractAndVerifyApp(zipURL: zipURL, into: stageDir)
            return (stageDir, extractedApp)
        } catch {
            try? FileManager.default.removeItem(at: stageDir)
            throw error
        }
    }

    private nonisolated static func verifySHA256(fileURL: URL, expectedHex: String) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            if chunk.isEmpty { return false }
            chunk.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = CC_SHA256_Update(&ctx, base, CC_LONG(ptr.count))
                }
            }
            return true
        }) {}
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &ctx)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        guard actual.caseInsensitiveCompare(expectedHex) == .orderedSame else {
            throw NSError(domain: "TailRemoteUpdater", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Downloaded update failed SHA-256 integrity check."
            ])
        }
    }

    private nonisolated static func extractAndVerifyApp(zipURL: URL, into stageDir: URL) throws -> URL {
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-xk", zipURL.path, stageDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw NSError(domain: "TailRemoteUpdater", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Could not extract update archive."
            ])
        }

        let items = try FileManager.default.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil)
        guard let newApp = items.first(where: { $0.pathExtension == "app" }) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive did not contain TailRemote.app."
            ])
        }

        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--deep", "--strict", newApp.path]
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else {
            throw NSError(domain: "TailRemoteUpdater", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Update package failed macOS code signature verification."
            ])
        }

        // If the running app has a real Apple Team ID, require the downloaded update to match it.
        if let currentTeam = codeSigningTeamID(for: Bundle.main.bundleURL), !currentTeam.isEmpty {
            let nextTeam = codeSigningTeamID(for: newApp)
            guard nextTeam == currentTeam else {
                throw NSError(domain: "TailRemoteUpdater", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "Update signature Team ID does not match the installed app."
                ])
            }
        }
        return newApp
    }

    private nonisolated static func codeSigningTeamID(for appURL: URL) -> String? {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", "--verbose=2", appURL.path]
        proc.standardError = pipe
        proc.standardOutput = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            for line in output.split(separator: "\n") {
                if line.hasPrefix("TeamIdentifier=") {
                    let value = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespaces)
                    return value == "not set" ? nil : value
                }
            }
        } catch {}
        return nil
    }

    private nonisolated static func checkInstallWritable() throws {
        let targetApp = Bundle.main.bundleURL
        let parentDir = targetApp.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parentDir.path) && fm.isWritableFile(atPath: targetApp.path) else {
            throw NSError(domain: "TailRemoteUpdater", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "Cannot update \(targetApp.lastPathComponent) in \(parentDir.path) without write permission. Move TailRemote.app to ~/Applications or install the update manually."
            ])
        }
    }

    private nonisolated static func launchSwapHelper(newAppURL: URL, stageDir: URL) throws {
        let targetApp = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        PID="$1"
        NEW_APP="$2"
        TARGET_APP="$3"
        STAGE_DIR="$4"
        BACKUP="${TARGET_APP}.backup-$$"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        if mv "$TARGET_APP" "$BACKUP" 2>/dev/null; then
          if mv "$NEW_APP" "$TARGET_APP" 2>/dev/null && open "$TARGET_APP"; then
            rm -rf "$BACKUP" "$STAGE_DIR"
            exit 0
          fi
          rm -rf "$TARGET_APP"
          mv "$BACKUP" "$TARGET_APP"
        fi
        open "$TARGET_APP"
        rm -rf "$STAGE_DIR"
        exit 1
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "tailremote-updater", String(pid), newAppURL.path, targetApp.path, stageDir.path]
        try proc.run()
    }
}
