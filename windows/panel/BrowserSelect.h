#pragma once

#include <array>
#include <string>
#include <string_view>

namespace panel_ui {

enum class BrowserFamily {
    Chrome,
    Edge,
    Brave,
    Chromium,
    Helium,
    Vivaldi,
};

inline constexpr std::array<BrowserFamily, 6> kAppModeFallbackOrder = {
    BrowserFamily::Chrome,
    BrowserFamily::Edge,
    BrowserFamily::Brave,
    BrowserFamily::Chromium,
    BrowserFamily::Helium,
    BrowserFamily::Vivaldi,
};

inline std::wstring toAsciiLower(std::wstring_view s) {
    std::wstring out(s);
    for (auto &ch : out) {
        if (ch >= L'A' && ch <= L'Z')
            ch = wchar_t(ch - L'A' + L'a');
    }
    return out;
}

inline std::wstring normalizeExePath(std::wstring_view raw) {
    size_t start = 0;
    size_t end = raw.size();
    while (start < end && (raw[start] == L' ' || raw[start] == L'\t' || raw[start] == L'\r' || raw[start] == L'\n'))
        ++start;
    while (end > start && (raw[end - 1] == L' ' || raw[end - 1] == L'\t' || raw[end - 1] == L'\r' || raw[end - 1] == L'\n'))
        --end;
    if (end - start >= 2 && raw[start] == L'"' && raw[end - 1] == L'"') {
        ++start;
        --end;
    }
    return std::wstring(raw.substr(start, end - start));
}

inline std::wstring extractLowerExeName(std::wstring_view exePathOrName) {
    std::wstring clean = normalizeExePath(exePathOrName);
    size_t pos = clean.find_last_of(L"\\/");
    std::wstring_view name = (pos == std::wstring::npos) ? std::wstring_view(clean) : std::wstring_view(clean).substr(pos + 1);
    return toAsciiLower(name);
}

inline bool isSystemUrlWrapperExe(std::wstring_view exePathOrName) {
    std::wstring fname = extractLowerExeName(exePathOrName);
    if (fname.size() <= 4 || fname.compare(fname.size() - 4, 4, L".exe") != 0)
        return true;
    return fname == L"openwith.exe" || fname == L"launchwinapp.exe" || fname == L"rundll32.exe";
}

inline bool hasRecognizedChromeVendorPath(std::wstring_view lowerPath) {
    std::wstring norm(lowerPath);
    for (auto &ch : norm) {
        if (ch == L'/')
            ch = L'\\';
    }
    static constexpr std::wstring_view kVendors[] = {
        L"\\google\\chrome",
        L"\\chromium\\",
        L"\\imput\\helium\\",
        L"\\helium\\",
    };
    for (auto seg : kVendors) {
        if (norm.find(seg) != std::wstring::npos)
            return true;
    }
    return false;
}

inline bool isRecognizedChromiumAppModeExe(std::wstring_view exePathOrName) {
    std::wstring clean = normalizeExePath(exePathOrName);
    if (clean.empty())
        return false;
    std::wstring fname = extractLowerExeName(clean);
    if (fname.size() <= 4 || fname.compare(fname.size() - 4, 4, L".exe") != 0)
        return false;
    if (fname == L"msedge.exe" || fname == L"brave.exe" || fname == L"chromium.exe" ||
        fname == L"helium.exe" || fname == L"vivaldi.exe") {
        return true;
    }
    if (fname == L"chrome.exe") {
        return hasRecognizedChromeVendorPath(toAsciiLower(clean));
    }
    return false;
}

template <typename FindInstalledFn>
std::wstring resolveAppModeBrowser(std::wstring_view defaultHttpsExe, FindInstalledFn &&findInstalled) {
    std::wstring cleanDefault = normalizeExePath(defaultHttpsExe);
    if (!cleanDefault.empty() && isRecognizedChromiumAppModeExe(cleanDefault))
        return cleanDefault;
    for (BrowserFamily family : kAppModeFallbackOrder) {
        std::wstring installed = normalizeExePath(findInstalled(family));
        if (!installed.empty())
            return installed;
    }
    return {};
}

} // namespace panel_ui
