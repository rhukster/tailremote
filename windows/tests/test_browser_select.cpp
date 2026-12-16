#include "../panel/BrowserSelect.h"

#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>

using namespace panel_ui;

static int g_checks = 0;

#define CHECK(cond)                                                                      \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(cond)) {                                                                   \
            std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);         \
            std::exit(1);                                                                \
        }                                                                                \
    } while (0)

static void testRecognizedAndExcludedExes() {
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Program Files\\Google\\Chrome Beta\\Application\\chrome.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"\"C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\MSEDGE.EXE\""));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Chromium\\Application\\chrome.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Chromium\\Application\\chromium.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\imput\\Helium\\Application\\helium.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\imput\\Helium\\Application\\chrome.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Helium\\Application\\chrome.exe"));
    CHECK(isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Vivaldi\\Application\\vivaldi.exe"));

    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\UnrecognizedBrowser\\chrome.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"chrome.exe"));

    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Program Files\\Mozilla Firefox\\firefox.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Programs\\Opera\\opera.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Programs\\Opera GX\\launcher.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Arc\\Arc.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Users\\u\\AppData\\Local\\Dia\\Dia.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Program Files\\Zen Browser\\zen.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Windows\\System32\\OpenWith.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Windows\\System32\\LaunchWinApp.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L"C:\\Windows\\System32\\rundll32.exe"));
    CHECK(!isRecognizedChromiumAppModeExe(L""));
}

static void testDefaultWinsOverInstalledChrome() {
    const std::map<BrowserFamily, std::wstring> allInstalled = {
        {BrowserFamily::Chrome, L"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"},
        {BrowserFamily::Edge, L"C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe"},
        {BrowserFamily::Brave, L"C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe"},
        {BrowserFamily::Chromium, L"C:\\Users\\u\\AppData\\Local\\Chromium\\Application\\chrome.exe"},
        {BrowserFamily::Helium, L"C:\\Users\\u\\AppData\\Local\\imput\\Helium\\Application\\helium.exe"},
        {BrowserFamily::Vivaldi, L"C:\\Users\\u\\AppData\\Local\\Vivaldi\\Application\\vivaldi.exe"},
    };
    auto finder = [&](BrowserFamily f) -> std::wstring {
        auto it = allInstalled.find(f);
        return it == allInstalled.end() ? L"" : it->second;
    };

    const std::wstring recognizedDefaults[] = {
        L"C:\\Users\\u\\AppData\\Local\\imput\\Helium\\Application\\helium.exe",
        L"C:\\Users\\u\\AppData\\Local\\Vivaldi\\Application\\vivaldi.exe",
        L"C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe",
        L"C:\\Program Files\\BraveSoftware\\Brave-Browser\\Application\\brave.exe",
        L"C:\\Users\\u\\AppData\\Local\\Chromium\\Application\\chrome.exe",
    };
    for (const auto &def : recognizedDefaults) {
        CHECK(resolveAppModeBrowser(def, finder) == def);
    }
}

static void testFallbackOrderAndEmptyFallback() {
    const std::pair<BrowserFamily, std::wstring> ordered[] = {
        {BrowserFamily::Chrome, L"C:\\chrome.exe"},
        {BrowserFamily::Edge, L"C:\\msedge.exe"},
        {BrowserFamily::Brave, L"C:\\brave.exe"},
        {BrowserFamily::Chromium, L"C:\\chromium\\chrome.exe"},
        {BrowserFamily::Helium, L"C:\\helium.exe"},
        {BrowserFamily::Vivaldi, L"C:\\vivaldi.exe"},
    };

    const std::wstring excludedDefaults[] = {
        L"C:\\Program Files\\Mozilla Firefox\\firefox.exe",
        L"C:\\Users\\u\\AppData\\Local\\Programs\\Opera\\opera.exe",
        L"C:\\Users\\u\\AppData\\Local\\Arc\\Arc.exe",
        L"C:\\Users\\u\\AppData\\Local\\Dia\\Dia.exe",
        L"C:\\Program Files\\Zen Browser\\zen.exe",
        L"C:\\UnrecognizedBrowser\\chrome.exe",
        L"",
    };

    for (size_t start = 0; start < 6; ++start) {
        std::map<BrowserFamily, std::wstring> subset;
        for (size_t i = start; i < 6; ++i)
            subset[ordered[i].first] = ordered[i].second;
        auto finder = [&](BrowserFamily f) -> std::wstring {
            auto it = subset.find(f);
            return it == subset.end() ? L"" : it->second;
        };
        for (const auto &def : excludedDefaults) {
            CHECK(resolveAppModeBrowser(def, finder) == ordered[start].second);
        }
    }

    auto emptyFinder = [](BrowserFamily) -> std::wstring { return L""; };
    CHECK(resolveAppModeBrowser(L"C:\\Program Files\\Mozilla Firefox\\firefox.exe", emptyFinder).empty());
}

int main() {
    testRecognizedAndExcludedExes();
    testDefaultWinsOverInstalledChrome();
    testFallbackOrderAndEmptyFallback();
    std::printf("PASS test_browser_select (%d checks)\n", g_checks);
    return 0;
}
