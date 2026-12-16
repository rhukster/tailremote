import Darwin
import Foundation
import Security

struct DirectNetworkConfig: Equatable, Sendable {
    static let defaultPort: UInt16 = 7444

    var enabled: Bool = false
    var port: UInt16 = defaultPort
    var token: String = ""

    var dictionary: [String: Any] {
        ["enabled": enabled, "port": Int(port), "token": token]
    }

    init(enabled: Bool = false, port: UInt16 = defaultPort, token: String = "") {
        self.enabled = enabled
        self.port = port
        self.token = token
    }

    init?(dictionary dict: [String: Any]) {
        guard let enabled = JSONObject.bool(dict, "enabled"),
              let port = JSONObject.int(dict, "port"), (0...65535).contains(port),
              let token = dict["token"] as? String else { return nil }
        self.enabled = enabled
        self.port = UInt16(port)
        self.token = token
    }

    private static let crockfordAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    static let shortTokenLength = 6

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: shortTokenLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        var chars = [UInt8]()
        chars.reserveCapacity(shortTokenLength)
        for b in bytes {
            chars.append(crockfordAlphabet[Int(b & 31)])
        }
        return String(decoding: chars, as: UTF8.self)
    }

    static func isShortToken(_ token: String) -> Bool {
        let bytes = Array(token.utf8)
        guard bytes.count == shortTokenLength else { return false }
        for b in bytes {
            if !crockfordAlphabet.contains(b) { return false }
        }
        return true
    }

    static func normalizeShortCandidate(_ candidate: String) -> String {
        var out = [UInt8]()
        out.reserveCapacity(candidate.utf8.count)
        for raw in candidate.utf8 {
            if raw == 0x20 || raw == 0x09 || raw == 0x0A || raw == 0x0D || raw == 0x2D {
                continue
            }
            var c = raw
            if c >= 0x61 && c <= 0x7A { c -= 32 }
            if c == 0x4F { c = 0x30 } // O -> 0
            else if c == 0x49 || c == 0x4C { c = 0x31 } // I, L -> 1
            out.append(c)
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func tokenMatches(_ candidate: String, expected: String) -> Bool {
        if isShortToken(expected) {
            return constantTimeEqual(normalizeShortCandidate(candidate), expected)
        }
        return constantTimeEqual(candidate, expected)
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
    }
}

struct DirectNetworkInterface: Equatable, Sendable {
    let name: String
    let address: String
    let label: String
}

enum DirectNetwork {
    enum PeerAddress: Equatable, Sendable {
        case v4(UInt32)
        case v6(UInt64, UInt64, scope: String?)

        var isLoopback: Bool {
            switch self {
            case .v4(let addr):
                return (addr & 0xFF00_0000) == 0x7F00_0000
            case .v6(let hi, let lo, _):
                return hi == 0 && lo == 1
            }
        }
    }

    static func parsePeerAddress(_ raw: String) -> PeerAddress? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.utf8.contains(0) else { return nil }
        var host = trimmed[...]
        if host.hasPrefix("[") {
            guard host.hasSuffix("]") else { return nil }
            host = host.dropFirst().dropLast()
        }
        var rawZone: String?
        if let pct = host.firstIndex(of: "%") {
            let zone = host[host.index(after: pct)...]
            guard !zone.isEmpty else { return nil }
            rawZone = String(zone)
            host = host[..<pct]
        }
        guard !host.isEmpty else { return nil }
        let ip = String(host)

        var v4 = in_addr()
        if ip.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            return .v4(UInt32(bigEndian: v4.s_addr))
        }

        var v6 = in6_addr()
        if ip.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            return peerAddress(fromIPv6: v6, rawZone: rawZone)
        }
        return nil
    }

    static func isLocalPeerIP(_ rawIP: String?) -> Bool {
        guard let rawIP, let target = parsePeerAddress(rawIP) else { return false }
        if target.isLoopback { return true }

        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return false }
        defer { freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, let addr = current.pointee.ifa_addr else { continue }
            switch target {
            case .v4(let targetV4):
                guard addr.pointee.sa_family == UInt8(AF_INET),
                      Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size else { continue }
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                if UInt32(bigEndian: sin.sin_addr.s_addr) == targetV4 { return true }
            case .v6:
                guard addr.pointee.sa_family == UInt8(AF_INET6),
                      Int(addr.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size else { continue }
                let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                let ifName = current.pointee.ifa_name.map { String(cString: $0) }
                let candidate = peerAddress(
                    fromIPv6: sin6.sin6_addr,
                    scopeID: sin6.sin6_scope_id,
                    fallbackZone: ifName
                )
                if candidate == target { return true }
            }
        }
        return false
    }

    static func isLocalPeerIP(_ rawIP: String?, localAddresses: [String]) -> Bool {
        guard let rawIP, let target = parsePeerAddress(rawIP) else { return false }
        if target.isLoopback { return true }
        return localAddresses.contains { parsePeerAddress($0) == target }
    }

    private static func canonicalScope(rawZone: String?, scopeID: UInt32, fallbackZone: String? = nil) -> String? {
        if let rawZone, !rawZone.isEmpty {
            if let numeric = UInt32(rawZone), numeric != 0 {
                return interfaceName(forIndex: numeric) ?? String(numeric)
            }
            return rawZone.lowercased()
        }
        if scopeID != 0 {
            return interfaceName(forIndex: scopeID) ?? String(scopeID)
        }
        if let fallbackZone, !fallbackZone.isEmpty {
            return fallbackZone.lowercased()
        }
        return nil
    }

    private static func interfaceName(forIndex index: UInt32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &buf) != nil else { return nil }
        return String(cString: buf).lowercased()
    }

    private static func peerAddress(
        fromIPv6 addr: in6_addr,
        rawZone: String? = nil,
        scopeID: UInt32 = 0,
        fallbackZone: String? = nil
    ) -> PeerAddress {
        var copy = addr
        return withUnsafeBytes(of: &copy) { raw in
            let b = raw.bindMemory(to: UInt8.self)
            var isV4Mapped = b[10] == 0xFF && b[11] == 0xFF
            if isV4Mapped {
                for i in 0..<10 where b[i] != 0 {
                    isV4Mapped = false
                    break
                }
            }
            if isV4Mapped {
                let v4 = (UInt32(b[12]) << 24) | (UInt32(b[13]) << 16) | (UInt32(b[14]) << 8) | UInt32(b[15])
                return .v4(v4)
            }
            let isLinkLocal = b[0] == 0xFE && (b[1] & 0xC0) == 0x80
            let kameScope: UInt32 = isLinkLocal ? ((UInt32(b[2]) << 8) | UInt32(b[3])) : 0
            var hi: UInt64 = 0
            for i in 0..<8 {
                let byte = (isLinkLocal && (i == 2 || i == 3)) ? 0 : b[i]
                hi = (hi << 8) | UInt64(byte)
            }
            var lo: UInt64 = 0
            for i in 8..<16 {
                lo = (lo << 8) | UInt64(b[i])
            }
            let scope: String? = isLinkLocal
                ? canonicalScope(rawZone: rawZone, scopeID: scopeID != 0 ? scopeID : kameScope, fallbackZone: fallbackZone)
                : nil
            return .v6(hi, lo, scope: scope)
        }
    }

    static func interfaces() -> [DirectNetworkInterface] {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }

        var seen: [String] = []
        var results: [DirectNetworkInterface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &hostBuffer, socklen_t(hostBuffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostBuffer)
            guard !isExcludedIPv4(ip), !seen.contains(ip) else { continue }
            seen.append(ip)

            let name = String(cString: current.pointee.ifa_name)
            let kind = classify(ip: ip, interfaceName: name)
            results.append(DirectNetworkInterface(name: name, address: ip, label: "\(kind) · \(ip)"))
        }

        return results.insertionSorted { lhs, rhs in
            let lRank = sortRank(lhs)
            let rRank = sortRank(rhs)
            if lRank != rRank { return lRank < rRank }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.address < rhs.address
        }
    }

    static func resolveHostIP(hostHeader: String?, clientIP: String?) -> String? {
        let active = interfaces()
        guard !active.isEmpty else { return nil }
        if let rawHost = hostHeader {
            let host = stripPort(rawHost)
            if let matched = active.first(where: { $0.address == host }) {
                return matched.address
            }
        }
        if let clientIP {
            let clientParts = clientIP.split(separator: ".")
            if clientParts.count == 4 {
                let prefix24 = clientParts.prefix(3).joined(separator: ".") + "."
                if let matched = active.first(where: { $0.address.hasPrefix(prefix24) }) {
                    return matched.address
                }
                let prefix16 = clientParts.prefix(2).joined(separator: ".") + "."
                if let matched = active.first(where: { $0.address.hasPrefix(prefix16) }) {
                    return matched.address
                }
            }
        }
        return active.first?.address
    }

    static func shareURL(ip: String, port: UInt16, token: String) -> String {
        if DirectNetworkConfig.isShortToken(token) {
            return "http://\(ip):\(port)/t/\(token)"
        }
        return "http://\(ip):\(port)/?token=\(token)"
    }

    static func qrURL(ip: String, port: UInt16, token: String) -> String {
        if DirectNetworkConfig.isShortToken(token) {
            return "HTTP://\(ip):\(port)/T/\(token)"
        }
        return shareURL(ip: ip, port: port, token: token)
    }

    static func baseURL(ip: String, port: UInt16) -> String {
        "http://\(ip):\(port)"
    }

    static func isExcludedIPv4(_ ip: String) -> Bool {
        ip.hasPrefix("127.") ||
        ip.hasPrefix("169.254.") ||
        ip.hasPrefix("198.18.") ||
        ip.hasPrefix("198.19.")
    }

    static func stripPort(_ authority: String) -> String {
        if authority.hasPrefix("[") {
            if let end = authority.firstIndex(of: "]") {
                return String(authority[authority.index(after: authority.startIndex)..<end])
            }
            return authority
        }
        if let colon = authority.lastIndex(of: ":") {
            return String(authority[..<colon])
        }
        return authority
    }

    private static func classify(ip: String, interfaceName: String) -> String {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4 {
            if parts[0] == 100 && (64...127).contains(parts[1]) {
                return "VPN"
            }
            if interfaceName.hasPrefix("utun") || interfaceName.hasPrefix("wg") || interfaceName.hasPrefix("zt") {
                return "VPN"
            }
            if parts[0] == 192 && parts[1] == 168 {
                return "LAN"
            }
            if parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) {
                return interfaceName.hasPrefix("en") ? "LAN" : "Private"
            }
        }
        return interfaceName
    }

    private static func sortRank(_ item: DirectNetworkInterface) -> Int {
        if item.label.hasPrefix("LAN") && item.name.hasPrefix("en") { return 0 }
        if item.label.hasPrefix("LAN") { return 1 }
        if item.label.hasPrefix("VPN") { return 2 }
        if item.label.hasPrefix("Private") { return 3 }
        return 4
    }
}

enum JSONObject {
    static func decode(_ data: Data) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw PlatformError("Invalid JSON object.", status: 400)
        }
        return dict
    }

    static func bool(_ dict: [String: Any], _ key: String) -> Bool? {
        guard let num = dict[key] as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    static func int(_ dict: [String: Any], _ key: String) -> Int? {
        guard let num = dict[key] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: num)
    }

    static func double(_ dict: [String: Any], _ key: String) -> Double? {
        guard let num = dict[key] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        return num.doubleValue
    }

    static func optBool(_ dict: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let v = bool(dict, key) else { throw PlatformError("Invalid \(key).", status: 400) }
        return v
    }

    static func optInt(_ dict: [String: Any], _ key: String) throws -> Int? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let v = int(dict, key) else { throw PlatformError("Invalid \(key).", status: 400) }
        return v
    }

    static func optString(_ dict: [String: Any], _ key: String) throws -> String? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        guard let v = raw as? String else { throw PlatformError("Invalid \(key).", status: 400) }
        return v
    }
}

enum SettingsStore {
    private static let lock = NSLock()

    static var defaultURL: URL {
        if let override = ProcessInfo.processInfo.environment["TAILREMOTE_SETTINGS_PATH"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appending(path: "TailRemote/settings.json")
    }

    static func loadDirectNetwork(from url: URL = defaultURL) -> DirectNetworkConfig {
        guard let sub = readDictionary(from: url)["directNetwork"] as? [String: Any],
              var decoded = DirectNetworkConfig(dictionary: sub) else {
            return DirectNetworkConfig()
        }
        if decoded.port == 0 { decoded.port = DirectNetworkConfig.defaultPort }
        return decoded
    }

    static func saveDirectNetwork(_ config: DirectNetworkConfig, to url: URL = defaultURL) throws {
        try update(at: url) { root in
            root["directNetwork"] = config.dictionary
        }
    }

    static func loadSkippedUpdateVersion(from url: URL = defaultURL) -> String? {
        readDictionary(from: url)["skippedUpdateVersion"] as? String
    }

    static func saveSkippedUpdateVersion(_ version: String?, to url: URL = defaultURL) {
        try? update(at: url) { root in
            if let version, !version.isEmpty {
                root["skippedUpdateVersion"] = version
            } else {
                root.removeValue(forKey: "skippedUpdateVersion")
            }
        }
    }

    static func update(at url: URL = defaultURL, _ mutate: (inout [String: Any]) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        var root = readDictionaryUnlocked(from: url)
        mutate(&root)
        try writeDictionaryUnlocked(root, to: url)
    }

    static func readDictionary(from url: URL = defaultURL) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return readDictionaryUnlocked(from: url)
    }

    static func writeDictionary(_ dict: [String: Any], to url: URL = defaultURL) throws {
        lock.lock()
        defer { lock.unlock() }
        try writeDictionaryUnlocked(dict, to: url)
    }

    private static func readDictionaryUnlocked(from url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private static func writeDictionaryUnlocked(_ dict: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}
