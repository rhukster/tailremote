#include "panel/tr_panel_browser.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;

#define CHECK(cond)                                                              \
    do {                                                                         \
        ++g_checks;                                                              \
        if (!(cond)) {                                                           \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);      \
            exit(1);                                                             \
        }                                                                        \
    } while (0)

typedef struct {
    const char *const *bins;
    size_t bin_count;
    const char *const *flatpaks;
    size_t flatpak_count;
} fake_env_t;

static bool fake_find_in_path(const char *cmd, void *ctx) {
    const fake_env_t *env = (const fake_env_t *)ctx;
    for (size_t i = 0; i < env->bin_count; ++i) {
        if (strcmp(cmd, env->bins[i]) == 0) {
            return true;
        }
    }
    return false;
}

static bool fake_has_flatpak(const char *app_id, void *ctx) {
    const fake_env_t *env = (const fake_env_t *)ctx;
    for (size_t i = 0; i < env->flatpak_count; ++i) {
        if (strcmp(app_id, env->flatpaks[i]) == 0) {
            return true;
        }
    }
    return false;
}

static void test_default_wins_over_chrome(void) {
    static const char *const kAll[] = {
        "google-chrome-stable",
        "google-chrome-beta",
        "microsoft-edge-stable",
        "microsoft-edge-beta",
        "brave-browser",
        "brave-browser-nightly",
        "chromium",
        "helium",
        "vivaldi-stable",
        "vivaldi-snapshot",
    };
    fake_env_t env = { kAll, sizeof(kAll) / sizeof(kAll[0]), NULL, 0 };

    const struct {
        const char *desktop;
        const char *expected;
    } cases[] = {
        { "helium.desktop\n", "helium" },
        { "net.imput.helium.desktop", "helium" },
        { "vivaldi-stable.desktop", "vivaldi-stable" },
        { "vivaldi-snapshot.desktop", "vivaldi-snapshot" },
        { "microsoft-edge.desktop", "microsoft-edge-stable" },
        { "microsoft-edge-beta.desktop", "microsoft-edge-beta" },
        { "brave-browser.desktop", "brave-browser" },
        { "brave-browser-nightly.desktop", "brave-browser-nightly" },
        { "chromium.desktop", "chromium" },
        { "org.chromium.Chromium.desktop", "chromium" },
        { "google-chrome-beta.desktop", "google-chrome-beta" },
    };

    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        tr_panel_browser_choice_t c =
            tr_panel_select_app_mode_browser(cases[i].desktop, fake_find_in_path, fake_has_flatpak, &env);
        CHECK(c.kind == TR_PANEL_BROWSER_NATIVE && c.target != NULL && strcmp(c.target, cases[i].expected) == 0);
    }
}

static void test_flatpak_default_selection(void) {
    static const char *const kBinsWithFlatpak[] = {
        "flatpak",
        "google-chrome-stable",
    };
    static const char *const kInstalledFlatpaks[] = {
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.vivaldi.Vivaldi",
        "net.imput.helium",
        "com.microsoft.Edge",
        "com.google.Chrome",
    };
    fake_env_t env = {
        kBinsWithFlatpak,
        sizeof(kBinsWithFlatpak) / sizeof(kBinsWithFlatpak[0]),
        kInstalledFlatpaks,
        sizeof(kInstalledFlatpaks) / sizeof(kInstalledFlatpaks[0]),
    };

    /* Flatpak default wins over installed native Chrome */
    const struct {
        const char *desktop;
        const char *expected_id;
    } flatpak_cases[] = {
        { "org.chromium.Chromium.desktop\n", "org.chromium.Chromium" },
        { "com.brave.Browser.desktop", "com.brave.Browser" },
        { "com.vivaldi.Vivaldi.desktop", "com.vivaldi.Vivaldi" },
        { "net.imput.helium.desktop", "net.imput.helium" },
        { "com.microsoft.Edge.desktop", "com.microsoft.Edge" },
        { "com.google.Chrome.desktop", "com.google.Chrome" },
    };
    for (size_t i = 0; i < sizeof(flatpak_cases) / sizeof(flatpak_cases[0]); ++i) {
        tr_panel_browser_choice_t c =
            tr_panel_select_app_mode_browser(flatpak_cases[i].desktop, fake_find_in_path, fake_has_flatpak, &env);
        CHECK(c.kind == TR_PANEL_BROWSER_FLATPAK && c.target != NULL &&
              strcmp(c.target, flatpak_cases[i].expected_id) == 0);
    }

    /* Excluded Flatpak default (Zen / Firefox / Opera) falls back to native Chrome */
    tr_panel_browser_choice_t zen =
        tr_panel_select_app_mode_browser("app.zen_browser.zen.desktop", fake_find_in_path, fake_has_flatpak, &env);
    CHECK(zen.kind == TR_PANEL_BROWSER_NATIVE && zen.target != NULL && strcmp(zen.target, "google-chrome-stable") == 0);

    /* When Flatpak app is not installed, falls back to native PATH binary */
    fake_env_t no_fp_app = { kBinsWithFlatpak, sizeof(kBinsWithFlatpak) / sizeof(kBinsWithFlatpak[0]), NULL, 0 };
    tr_panel_browser_choice_t missing =
        tr_panel_select_app_mode_browser("org.chromium.Chromium.desktop", fake_find_in_path, fake_has_flatpak, &no_fp_app);
    CHECK(missing.kind == TR_PANEL_BROWSER_NATIVE && missing.target != NULL &&
          strcmp(missing.target, "google-chrome-stable") == 0);

    /* When Flatpak is installed but no native browsers exist, Flatpak default still launches */
    static const char *const kFlatpakOnly[] = { "flatpak" };
    fake_env_t fp_only = {
        kFlatpakOnly, 1,
        kInstalledFlatpaks, sizeof(kInstalledFlatpaks) / sizeof(kInstalledFlatpaks[0]),
    };
    tr_panel_browser_choice_t chromium_fp =
        tr_panel_select_app_mode_browser("org.chromium.Chromium.desktop", fake_find_in_path, fake_has_flatpak, &fp_only);
    CHECK(chromium_fp.kind == TR_PANEL_BROWSER_FLATPAK && chromium_fp.target != NULL &&
          strcmp(chromium_fp.target, "org.chromium.Chromium") == 0);
}

static void test_excluded_defaults_and_fallback_order(void) {
    static const char *const kOrdered[] = {
        "google-chrome-stable",
        "microsoft-edge-stable",
        "brave-browser",
        "chromium",
        "helium",
        "vivaldi-stable",
    };
    static const char *const kExcluded[] = {
        "firefox.desktop\n",
        "opera.desktop",
        "opera-beta.desktop",
        "arc.desktop",
        "dia.desktop",
        "zen.desktop",
        "app.zen_browser.zen.desktop",
        "",
        NULL,
    };

    const size_t n = sizeof(kOrdered) / sizeof(kOrdered[0]);
    for (size_t start = 0; start < n; ++start) {
        fake_env_t env = { kOrdered + start, n - start, NULL, 0 };
        for (size_t e = 0; e < sizeof(kExcluded) / sizeof(kExcluded[0]); ++e) {
            tr_panel_browser_choice_t c =
                tr_panel_select_app_mode_browser(kExcluded[e], fake_find_in_path, fake_has_flatpak, &env);
            CHECK(c.kind == TR_PANEL_BROWSER_NATIVE && c.target != NULL && strcmp(c.target, kOrdered[start]) == 0);
        }
    }
}

static void test_none_installed_returns_none(void) {
    fake_env_t empty = { NULL, 0, NULL, 0 };
    CHECK(tr_panel_select_app_mode_browser("firefox.desktop", fake_find_in_path, fake_has_flatpak, &empty).kind ==
          TR_PANEL_BROWSER_NONE);
    CHECK(tr_panel_select_app_mode_browser("helium.desktop", fake_find_in_path, fake_has_flatpak, &empty).kind ==
          TR_PANEL_BROWSER_NONE);
    CHECK(tr_panel_select_app_mode_browser("org.chromium.Chromium.desktop", fake_find_in_path, fake_has_flatpak, &empty).kind ==
          TR_PANEL_BROWSER_NONE);
}

int main(void) {
    test_default_wins_over_chrome();
    test_flatpak_default_selection();
    test_excluded_defaults_and_fallback_order();
    test_none_installed_returns_none();
    printf("PASS test_panel_browser (%d checks)\n", g_checks);
    return 0;
}
