#pragma once
#include "Json.h"
#include "WakeOnLAN.h"
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>
namespace tv {
enum class TailnetErrKind { None, Transient, Fatal };
enum class ServeRouteState {
    AlreadyConfigured,
    NeedsConfigure,
    PublicFunnel,
    Conflict,
};

inline bool isOwnServeWebEntry(JsonVal webEntry, uint16_t localPort = 17581) {
    if (!webEntry.isObject()) return false;
    auto handlers = webEntry["Handlers"];
    if (!handlers.isObject() || handlers.size() != 1) return false;
    auto rootHandler = handlers["/"];
    if (!rootHandler.isObject()) return false;
    if (rootHandler.contains("Path") || rootHandler.contains("Text")) return false;
    const std::string proxy = rootHandler.str("Proxy");
    const std::string portStr = std::to_string(localPort);
    return proxy == ("http://127.0.0.1:" + portStr) || proxy == ("http://localhost:" + portStr);
}

inline ServeRouteState evaluateServeConfig(
    JsonVal config,
    std::string_view authority,
    uint16_t remotePort = 7443,
    uint16_t localPort = 17581) {
    const std::string portKey = std::to_string(remotePort);
    const std::string portSuffix = ":" + portKey;
    bool publicFunnel = false;
    config["AllowFunnel"].forEachObject([&](std::string_view key, JsonVal val) {
        if (key.ends_with(portSuffix) && val.boolean(false)) publicFunnel = true;
    });
    if (publicFunnel) {
        return ServeRouteState::PublicFunnel;
    }

    auto tcpMap = config["TCP"];
    const bool tcpExists = tcpMap.isObject() && tcpMap.contains(portKey);
    const bool tcpIsHttps = tcpExists && tcpMap[portKey].isObject() && tcpMap[portKey].boolean("HTTPS", false);

    if (tcpExists && !tcpIsHttps) {
        return ServeRouteState::Conflict;
    }

    size_t portWebCount = 0;
    bool hasCurrentAuthority = false;
    bool allPortWebEntriesAreOurs = true;

    config["Web"].forEachObject([&](std::string_view key, JsonVal val) {
        if (!key.ends_with(portSuffix)) return;
        ++portWebCount;
        if (key == authority) hasCurrentAuthority = true;
        if (!isOwnServeWebEntry(val, localPort)) allPortWebEntriesAreOurs = false;
    });

    if (portWebCount == 0) {
        return tcpExists ? ServeRouteState::Conflict : ServeRouteState::NeedsConfigure;
    }
    if (!allPortWebEntriesAreOurs) {
        return ServeRouteState::Conflict;
    }
    if (tcpIsHttps && hasCurrentAuthority) {
        return ServeRouteState::AlreadyConfigured;
    }
    return ServeRouteState::NeedsConfigure;
}
bool tailscale(std::wstring args, std::string& out, std::string& err, TailnetErrKind* kindOut = nullptr);
struct TailnetPeer {
    std::string id, name, dns, os, curAddr, relay, url, deviceType, lastSeen;
    bool online = true;
    bool active = false;
    bool available = true;
    bool viewing = false;
    std::optional<int> latencyMs;
    std::string networkPath;
    std::vector<std::string> ips;
    std::vector<LanInterface> lan;
    std::string activeNetworkPath() const;
};
struct Tailnet {
    std::string authority, ip, error;
    std::vector<std::string> selfIps;
    std::vector<std::string> certDomains;
    std::vector<TailnetPeer> peers;
};
struct TailnetResult {
    Tailnet net;
    TailnetErrKind errKind = TailnetErrKind::None;
    std::string error;
    bool ok() const { return errKind == TailnetErrKind::None; }
};
TailnetResult readTailnet();
std::vector<TailnetPeer> availableDesktops(
    const std::vector<TailnetPeer>& peers,
    std::function<void(const std::vector<TailnetPeer>&)> onPartial = nullptr);
bool reverseActive(const std::string& dns, bool switchDirection);
std::string deviceName();
std::string deviceType();
bool launchAtLogin();
void ensureDefaultLaunchAtLogin();
std::string resolvedLanguage();
std::string skippedUpdateVersion();
bool saveSettings(JsonVal, std::string* err = nullptr);
bool configureServe(const Tailnet&, std::string& err, TailnetErrKind* kindOut = nullptr);
std::wstring executableDirectory();
} // namespace tv
