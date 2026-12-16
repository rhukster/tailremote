#include "media/VirtualDisplayPolicy.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

using namespace tv::vdd::policy;

static int g_checks = 0;

#define CHECK(cond)                                                              \
    do {                                                                         \
        ++g_checks;                                                              \
        if (!(cond)) {                                                           \
            std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            std::exit(1);                                                        \
        }                                                                        \
    } while (0)

static uint32_t selectRefreshRate(std::initializer_list<uint32_t> candidates, uint32_t preferredHz) {
    uint32_t bestHz = 0;
    bool hasBest = false;
    for (uint32_t hz : candidates) {
        if (isBetterRefreshRate(hz, bestHz, hasBest, preferredHz)) {
            bestHz = hz;
            hasBest = true;
        }
    }
    return bestHz;
}

static void testPreferredRefreshRatePreservation() {
    CHECK(selectRefreshRate({60, 90, 120}, 120) == 120);
    CHECK(selectRefreshRate({120, 90, 60}, 120) == 120);
    CHECK(selectRefreshRate({60, 90, 120, 144}, 120) == 120);
    CHECK(selectRefreshRate({60, 90}, 120) == 90);
    CHECK(selectRefreshRate({60, 120}, 90) == 120);
    CHECK(selectRefreshRate({120, 60}, 90) == 120);
    CHECK(selectRefreshRate({60, 90, 120}, 60) == 60);
    CHECK(selectRefreshRate({0, 1, 60, 120}, 120) == 120);
    CHECK(selectRefreshRate({120, 0, 1}, 120) == 120);
}

static void testDefaultInitialCreationSelection() {
    CHECK(selectRefreshRate({60, 90, 120}, 0) == 60);
    CHECK(selectRefreshRate({120, 90, 60}, 0) == 60);
    CHECK(selectRefreshRate({60, 90, 120}, 1) == 60);
    CHECK(selectRefreshRate({50, 75}, 0) == 75);
    CHECK(selectRefreshRate({75, 50}, 0) == 75);
    CHECK(selectRefreshRate({0, 1, 75}, 0) == 75);
    CHECK(!isBetterRefreshRate(60, 60, true, 0));
    CHECK(!isBetterRefreshRate(120, 120, true, 120));
}

static void testCurrentModeSatisfactory() {
    CHECK(!isCurrentModeSatisfactory(1920, 1080, 60, 1920, 1080, 120));
    CHECK(isCurrentModeSatisfactory(1920, 1080, 120, 1920, 1080, 120));
    CHECK(isCurrentModeSatisfactory(1920, 1080, 60, 1920, 1080, 0));
    CHECK(isCurrentModeSatisfactory(1920, 1080, 60, 1920, 1080, 1));
    CHECK(!isCurrentModeSatisfactory(2560, 1440, 120, 1920, 1080, 120));
}

static void testSanitizeXmlRefreshRate() {
    CHECK(sanitizeXmlRefreshRate(0) == 60);
    CHECK(sanitizeXmlRefreshRate(1) == 60);
    CHECK(sanitizeXmlRefreshRate(10) == 60);
    CHECK(sanitizeXmlRefreshRate(23) == 60);
    CHECK(sanitizeXmlRefreshRate(24) == 24);
    CHECK(sanitizeXmlRefreshRate(60) == 60);
    CHECK(sanitizeXmlRefreshRate(90) == 90);
    CHECK(sanitizeXmlRefreshRate(120) == 120);
    CHECK(sanitizeXmlRefreshRate(144) == 144);
    CHECK(sanitizeXmlRefreshRate(240) == 240);
    CHECK(sanitizeXmlRefreshRate(480) == 480);
    CHECK(sanitizeXmlRefreshRate(481) == 60);
    CHECK(sanitizeXmlRefreshRate(999) == 60);
}

static void testDriverStatePolicy() {
    CHECK(isDevNodeDisabled(kDnHasProblem, kCmProbDisabled, true));
    CHECK(isDevNodeDisabled(kDnHasProblem | 0x00000001u, kCmProbDisabled, true));
    CHECK(!isDevNodeDisabled(kDnHasProblem, 0u, true));
    CHECK(!isDevNodeDisabled(kDnHasProblem, 10u, true));
    CHECK(!isDevNodeDisabled(0u, kCmProbDisabled, true));
    CHECK(!isDevNodeDisabled(kDnHasProblem, kCmProbDisabled, false));

    CHECK(mergeDriverNodeState(DriverState::NotInstalled, false) == DriverState::Installed);
    CHECK(mergeDriverNodeState(DriverState::NotInstalled, true) == DriverState::Disabled);
    CHECK(mergeDriverNodeState(DriverState::Disabled, true) == DriverState::Disabled);
    CHECK(mergeDriverNodeState(DriverState::Disabled, false) == DriverState::Installed);
    CHECK(mergeDriverNodeState(DriverState::Installed, true) == DriverState::Installed);
    CHECK(mergeDriverNodeState(DriverState::Installed, false) == DriverState::Installed);

    CHECK(std::strcmp(cliVddStatusLabel(false, false), "none") == 0);
    CHECK(std::strcmp(cliVddStatusLabel(true, false), "installed") == 0);
    CHECK(std::strcmp(cliVddStatusLabel(true, true), "disabled") == 0);
    CHECK(std::strcmp(cliVddStatusLabel(false, true), "disabled") == 0);
}

int main() {
    testPreferredRefreshRatePreservation();
    testDefaultInitialCreationSelection();
    testCurrentModeSatisfactory();
    testSanitizeXmlRefreshRate();
    testDriverStatePolicy();
    std::printf("test_virtual_display_mode: %d checks passed\n", g_checks);
    return 0;
}
