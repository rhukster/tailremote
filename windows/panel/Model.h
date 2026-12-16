#pragma once
#include "I18n.h"
#include "Tailnet.h"
#include <windows.h>
#include <winhttp.h>
#include "Json.h"
#include <string>
#include <vector>
#include <optional>
#include <memory>

namespace panel {
struct Peer {
    std::wstring name, dns, url;
    std::optional<int> latencyMs;
    std::string networkPath;
    std::string deviceType = "laptop";
    bool viewing = false;
    std::string id;
    bool available = true;
    bool canWake = false;
    std::string mac;
    std::string lastSeen;
    bool operator==(const Peer &) const = default;
};
struct DirectAddress {
    std::wstring label, url, shareUrl, qrUrl;
};
struct Snapshot {
    std::wstring name, networkError, url;
    int displays = 0, connections = 0;
    bool reachable = false, login = false, remoteUnlock = false, writeFailed = false;
    bool hasVirtualDisplay = false, vddDriverInstalled = false;
    std::string virtualDisplayId;
    bool directEnabled = false;
    int directPort = 7444;
    std::wstring directError;
    std::vector<DirectAddress> directAddresses;
    std::string language = tv::i18n::detectSystemLanguage();
    std::string deviceType = tv::deviceType();
    std::string skippedUpdateVersion;
    std::string updateState = "idle";
    std::string updateCurrent, updateAvailable;
    double updateProgress = 0.0;
    std::vector<std::string> controllingPeerIds;
};
inline INTERNET_PORT apiPort() {
    static const INTERNET_PORT cached = []() -> INTERNET_PORT {
        wchar_t buf[16]{};
        DWORD n = GetEnvironmentVariableW(L"TAILREMOTE_PANEL_PORT", buf, ARRAYSIZE(buf));
        if (n > 0 && n < ARRAYSIZE(buf)) {
            wchar_t *end = nullptr;
            unsigned long v = wcstoul(buf, &end, 10);
            if (end && *end == L'\0' && v >= 1024 && v <= 65535)
                return static_cast<INTERNET_PORT>(v);
        }
        return 17581;
    }();
    return cached;
}
inline bool isIsolated() {
    return apiPort() != 17581;
}
inline const std::wstring &originHeader() {
    static const std::wstring hdr = L"Origin: http://127.0.0.1:" + std::to_wstring(apiPort()) + L"\r\n";
    return hdr;
}
inline const std::wstring &jsonHeaders() {
    static const std::wstring hdr = originHeader() + L"Content-Type: application/json\r\n";
    return hdr;
}
inline bool serviceInstalled() {
    if (isIsolated())
        return false;
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm)
        return false;
    SC_HANDLE svc = OpenServiceW(scm, L"TailRemote", SERVICE_QUERY_STATUS);
    bool ok = false;
    if (svc) {
        SERVICE_STATUS_PROCESS ssp{};
        DWORD needed = 0;
        ok = QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp),
                                  &needed) != FALSE;
        CloseServiceHandle(svc);
    }
    CloseServiceHandle(scm);
    return ok;
}
inline std::wstring wide(const std::string &str) {
    return tv::i18n::toWide(str);
}
using Internet = std::unique_ptr<void, decltype(&WinHttpCloseHandle)>;
inline tv::JsonDoc request(HINTERNET connection, const wchar_t *path, std::string body = {}, std::string *errOut = nullptr) {
    auto fail = [&](const char *msg) -> tv::JsonDoc {
        if (errOut) *errOut = msg;
        return {};
    };
    Internet req(WinHttpOpenRequest(connection, body.empty() ? L"GET" : L"POST", path, nullptr,
                                    WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0),
                 WinHttpCloseHandle);
    DWORD redirects = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    if (!req || !WinHttpSetOption(req.get(), WINHTTP_OPTION_REDIRECT_POLICY, &redirects, sizeof redirects) ||
        !WinHttpSendRequest(req.get(), jsonHeaders().c_str(),
                            -1, body.empty() ? nullptr : body.data(), DWORD(body.size()), DWORD(body.size()),
                            0) ||
        !WinHttpReceiveResponse(req.get(), nullptr))
        return fail("host unavailable");
    DWORD status = 0, size = sizeof status;
    if (!WinHttpQueryHeaders(req.get(), WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &status,
                             &size, nullptr) ||
        status != 200)
        return fail("host request failed");
    std::string response;
    char buffer[8192];
    DWORD count;
    do {
        if (!WinHttpReadData(req.get(), buffer, sizeof buffer, &count) ||
            response.size() + count > 2 * 1024 * 1024)
            return fail("invalid response");
        response.append(buffer, count);
    } while (count);
    auto doc = tv::JsonDoc::parse(response);
    if (!doc) return fail("invalid response");
    return doc;
}
inline Snapshot fetch(std::optional<bool> setting) {
    Snapshot s;
    s.writeFailed = setting.has_value();
    s.remoteUnlock = serviceInstalled();
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http)
        return s;
    WinHttpSetTimeouts(http.get(), 2000, 2000, 2000, 4000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn)
        return s;
    if (setting) {
        auto body = tv::MutJsonDoc::object();
        body.root().set("launchAtLogin", *setting);
        if (request(conn.get(), L"/api/settings", body.dump()))
            s.writeFailed = false;
    }
    auto statusDoc = request(conn.get(), L"/api/status");
    if (!statusDoc)
        return s;
    auto status = statusDoc.root();
    s.skippedUpdateVersion = status.str("skippedUpdateVersion");
    s.name = wide(status.str("name"));
    if (auto dt = status.str("deviceType"); !dt.empty()) s.deviceType = std::move(dt);
    s.url = wide(status.str("url"));
    s.networkError = wide(status.str("networkError"));
    auto displays = status["displays"];
    s.displays = int(displays.size());
    s.vddDriverInstalled = status.boolean("virtualDisplayDriverInstalled", false);
    displays.forEachArray([&](tv::JsonVal d) {
        if (!s.hasVirtualDisplay && d.isObject() && d.boolean("isVirtual", false)) {
            s.hasVirtualDisplay = true;
            s.virtualDisplayId = d.str("id", "virtual");
        }
    });
    s.connections = status.i32("connections", 0);
    status["sessions"].forEachArray([&](tv::JsonVal sess) {
        if (!sess.isObject()) return;
        auto pid = sess.str("peerId");
        if (!pid.empty()) s.controllingPeerIds.push_back(std::move(pid));
    });
    s.login = status.boolean("launchAtLogin", false);
    s.remoteUnlock = status.boolean("remoteUnlock", s.remoteUnlock);
    if (auto d = status["direct"]; d.isObject()) {
        s.directEnabled = d.boolean("enabled", false);
        s.directPort = d.i32("port", 7444);
        s.directError = wide(d.str("error"));
        d["addresses"].forEachArray([&](tv::JsonVal a) {
            if (!a.isObject()) return;
            s.directAddresses.push_back({
                wide(a.str("label")),
                wide(a.str("url")),
                wide(a.str("shareUrl")),
                wide(a.str("qrUrl")),
            });
        });
    }
    if (auto u = status["update"]; u.isObject()) {
        s.updateCurrent = u.str("current");
        s.updateState = u.str("state", "idle");
        s.updateAvailable = u.str("available");
        s.updateProgress = u.num("progress", 0.0);
    }
    s.reachable = true;
    return s;
}
inline bool postSettings(const std::string &payload) {
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http)
        return false;
    WinHttpSetTimeouts(http.get(), 2000, 2000, 2000, 4000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn)
        return false;
    return static_cast<bool>(request(conn.get(), L"/api/settings", payload));
}
inline std::optional<std::wstring> createVirtualDisplay(int width = 1920, int height = 1080, bool hiDPI = false) {
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http) return L"Host unavailable";
    WinHttpSetTimeouts(http.get(), 2000, 2000, 5000, 15000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn) return L"Host unavailable";
    auto body = tv::MutJsonDoc::object();
    body.root().set("width", width).set("height", height).set("hiDPI", hiDPI);
    std::string err;
    if (!request(conn.get(), L"/api/displays", body.dump(), &err))
        return wide(err.empty() ? "host request failed" : err);
    return std::nullopt;
}
inline std::optional<std::wstring> removeVirtualDisplay(const std::string &id = "virtual") {
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http) return L"Host unavailable";
    WinHttpSetTimeouts(http.get(), 2000, 2000, 5000, 15000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn) return L"Host unavailable";
    std::wstring path = L"/api/displays/" + wide(id.empty() ? "virtual" : id);
    Internet req(WinHttpOpenRequest(conn.get(), L"DELETE", path.c_str(), nullptr,
                                    WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0),
                 WinHttpCloseHandle);
    DWORD redirects = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    if (!req || !WinHttpSetOption(req.get(), WINHTTP_OPTION_REDIRECT_POLICY, &redirects, sizeof redirects) ||
        !WinHttpSendRequest(req.get(), originHeader().c_str(), -1, nullptr, 0, 0, 0) ||
        !WinHttpReceiveResponse(req.get(), nullptr))
        return L"Host unavailable";
    DWORD status = 0, size = sizeof status;
    if (!WinHttpQueryHeaders(req.get(), WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &status,
                             &size, nullptr) ||
        status != 200)
        return L"Could not remove virtual display";
    return std::nullopt;
}
inline std::optional<std::wstring> updateDirect(const std::string &payload) {
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http)
        return L"Host unavailable";
    WinHttpSetTimeouts(http.get(), 2000, 2000, 2000, 4000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn)
        return L"Host unavailable";
    std::string err;
    if (!request(conn.get(), L"/api/direct", payload, &err))
        return wide(err.empty() ? "host request failed" : err);
    return std::nullopt;
}
inline std::optional<tv::JsonDoc> fetchHostUpdateState() {
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http) return std::nullopt;
    WinHttpSetTimeouts(http.get(), 1500, 1500, 1500, 3000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn) return std::nullopt;
    auto doc = request(conn.get(), L"/api/status");
    if (!doc) return std::nullopt;
    return doc;
}
inline std::optional<tv::JsonDoc> requestHostUpdateCheck(bool manual, bool &hostReachable) {
    hostReachable = false;
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http) return std::nullopt;
    WinHttpSetTimeouts(http.get(), 2000, 2000, 5000, 20000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn) return std::nullopt;
    auto body = tv::MutJsonDoc::object();
    body.root().set("manual", manual);
    std::string err;
    auto doc = request(conn.get(), L"/api/update/check", body.dump(), &err);
    if (!doc) {
        if (err != "host unavailable") hostReachable = true;
        return std::nullopt;
    }
    hostReachable = true;
    return doc;
}
inline std::optional<tv::JsonDoc> startHostUpdateInstall(bool relaunchPanel, DWORD panelPid, bool &hostReachable) {
    hostReachable = false;
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http) return std::nullopt;
    WinHttpSetTimeouts(http.get(), 2000, 2000, 5000, 20000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn) return std::nullopt;
    auto body = tv::MutJsonDoc::object();
    body.root()
        .set("manual", true)
        .set("relaunchPanel", relaunchPanel)
        .set("panelPid", static_cast<uint64_t>(panelPid));
    std::string err;
    auto doc = request(conn.get(), L"/api/update/install", body.dump(), &err);
    if (!doc) {
        if (err != "host unavailable") hostReachable = true;
        return std::nullopt;
    }
    hostReachable = true;
    return doc;
}
struct DiscoverResult {
    std::vector<Peer> peers;
    bool complete = true;
};
inline std::optional<DiscoverResult> discover(bool progressive = false, size_t seen = 0) {
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http)
        return {};
    WinHttpSetTimeouts(http.get(), 2000, 2000, 2000, 30000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn)
        return {};
    std::wstring path = progressive ? (L"/api/peers?progressive=1&seen=" + std::to_wstring(seen)) : L"/api/peers";
    Internet req(WinHttpOpenRequest(conn.get(), L"GET", path.c_str(), nullptr,
                                    WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0),
                 WinHttpCloseHandle);
    DWORD redirects = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    if (!req || !WinHttpSetOption(req.get(), WINHTTP_OPTION_REDIRECT_POLICY, &redirects, sizeof redirects) ||
        !WinHttpSendRequest(req.get(), originHeader().c_str(), -1, nullptr, 0, 0, 0) ||
        !WinHttpReceiveResponse(req.get(), nullptr))
        return {};
    DWORD status = 0, size = sizeof status;
    if (!WinHttpQueryHeaders(req.get(), WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &status,
                             &size, nullptr) ||
        status != 200)
        return {};
    bool complete = true;
    wchar_t compBuf[16]{};
    DWORD compBytes = sizeof(compBuf);
    if (WinHttpQueryHeaders(req.get(), WINHTTP_QUERY_CUSTOM, L"X-Discovery-Complete", compBuf, &compBytes, nullptr)) {
        complete = (std::wstring_view(compBuf) != L"0");
    }
    std::string response;
    char buffer[8192];
    DWORD count = 0;
    do {
        if (!WinHttpReadData(req.get(), buffer, sizeof buffer, &count) ||
            response.size() + count > 2 * 1024 * 1024)
            return {};
        response.append(buffer, count);
    } while (count);
    auto peersDoc = tv::JsonDoc::parse(response);
    if (!peersDoc)
        return {};
    DiscoverResult out;
    out.complete = complete;
    peersDoc.root().forEachArray([&](tv::JsonVal p) {
        auto dns = wide(p.str("dns"));
        auto idStr = p.str("id");
        if (dns.empty() && idStr.empty())
            return;
        if (!dns.empty() &&
            dns.find_first_not_of(L"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.") !=
                dns.npos)
            return;
        std::optional<int> latencyMs;
        if (auto lat = p["latencyMs"]; lat.isInt()) latencyMs = lat.i32();
        auto urlStr = p.str("url");
        std::wstring url = urlStr.empty() ? (dns.empty() ? std::wstring() : (L"https://" + dns + L":7443")) : wide(urlStr);
        std::string dtype = p.str("deviceType", "laptop") == "desktop" ? "desktop" : "laptop";
        bool viewing = p.boolean("viewing", false);
        bool available = p.boolean("available", true);
        bool canWake = p.boolean("canWake", false);
        std::string mac = p.str("mac");
        std::string lastSeen = p.str("lastSeen");
        out.peers.push_back({wide(p.str("name", p.str("dns"))), dns, std::move(url), latencyMs, p.str("networkPath"),
                             std::move(dtype), viewing, std::move(idStr), available, canWake, std::move(mac), std::move(lastSeen)});
    });
    return out;
}
struct WakeCallResult {
    bool ok = false;
    std::string via;
    std::string error;
};
inline WakeCallResult wakePeer(const std::string &peerKey) {
    WakeCallResult res;
    Internet http(WinHttpOpen(L"TailRemote", WINHTTP_ACCESS_TYPE_NO_PROXY, nullptr, nullptr, 0),
                  WinHttpCloseHandle);
    if (!http) {
        res.error = "Could not open HTTP session.";
        return res;
    }
    WinHttpSetTimeouts(http.get(), 2000, 2000, 3000, 12000);
    Internet conn(WinHttpConnect(http.get(), L"127.0.0.1", apiPort(), 0), WinHttpCloseHandle);
    if (!conn) {
        res.error = "Could not connect to TailRemote host.";
        return res;
    }
    auto bodyDoc = tv::MutJsonDoc::object();
    bodyDoc.root().set("peer", peerKey);
    std::string body = bodyDoc.dump();
    Internet req(WinHttpOpenRequest(conn.get(), L"POST", L"/api/wake", nullptr,
                                    WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, 0),
                 WinHttpCloseHandle);
    DWORD redirects = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    const wchar_t *headers = jsonHeaders().c_str();
    if (!req || !WinHttpSetOption(req.get(), WINHTTP_OPTION_REDIRECT_POLICY, &redirects, sizeof redirects) ||
        !WinHttpSendRequest(req.get(), headers, -1, body.data(), DWORD(body.size()), DWORD(body.size()), 0) ||
        !WinHttpReceiveResponse(req.get(), nullptr)) {
        res.error = "TailRemote host did not respond.";
        return res;
    }
    DWORD status = 0, sz = sizeof status;
    WinHttpQueryHeaders(req.get(), WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, nullptr, &status, &sz, nullptr);
    std::string resp;
    char buf[2048];
    DWORD got = 0;
    while (WinHttpReadData(req.get(), buf, sizeof buf, &got) && got) {
        resp.append(buf, got);
        if (resp.size() > 32768) break;
    }
    auto doc = tv::JsonDoc::parse(resp);
    if (status == 200 && doc.isObject() && doc.root().boolean("ok", false)) {
        res.ok = true;
        res.via = doc.root().str("via");
        return res;
    }
    res.error = doc.isObject() ? doc.root().str("error") : "";
    if (res.error.empty()) res.error = "Could not send Wake-on-LAN packet.";
    return res;
}
} // namespace panel
