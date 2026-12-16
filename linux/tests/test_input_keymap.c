#include "tr_input_keymap.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;

#define CHECK(cond)                                                                      \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(cond)) {                                                                   \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);              \
            exit(1);                                                                     \
        }                                                                                \
    } while (0)

static bool span_contains(const char *start, const char *end, const char *needle) {
    const size_t nlen = strlen(needle);
    if (nlen == 0 || !start || !end || end < start) {
        return false;
    }
    const char *p = strstr(start, needle);
    return p != NULL && (p + nlen) <= end;
}

int main(void) {
    const size_t len = strlen(k_us_evdev_keymap);
    CHECK(sizeof(k_us_evdev_keymap) == len + 1u);

    int depth = 0;
    for (size_t i = 0; i < len; ++i) {
        if (k_us_evdev_keymap[i] == '{') {
            ++depth;
        } else if (k_us_evdev_keymap[i] == '}') {
            --depth;
            CHECK(depth >= 0);
        }
    }
    CHECK(depth == 0);

    const char *keycodes = strstr(k_us_evdev_keymap, "xkb_keycodes ");
    const char *types = strstr(k_us_evdev_keymap, "xkb_types ");
    const char *compat = strstr(k_us_evdev_keymap, "xkb_compatibility ");
    const char *symbols = strstr(k_us_evdev_keymap, "xkb_symbols ");
    CHECK(keycodes != NULL && types != NULL && compat != NULL && symbols != NULL);
    CHECK(keycodes < types && types < compat && compat < symbols);

    /* Xwayland requires indicator definitions so xkbcomp emits an indicators section */
    CHECK(span_contains(keycodes, types, "indicator 1 = \"Caps Lock\";"));
    CHECK(span_contains(keycodes, types, "indicator 2 = \"Num Lock\";"));
    CHECK(span_contains(keycodes, types, "indicator 3 = \"Scroll Lock\";"));

    const char *caps_ind = strstr(compat, "indicator \"Caps Lock\"");
    const char *num_ind = strstr(compat, "indicator \"Num Lock\"");
    const char *scroll_ind = strstr(compat, "indicator \"Scroll Lock\"");
    CHECK(caps_ind != NULL && caps_ind < symbols);
    CHECK(num_ind != NULL && num_ind < symbols);
    CHECK(scroll_ind != NULL && scroll_ind < symbols);
    CHECK(caps_ind < num_ind && num_ind < scroll_ind);

    CHECK(span_contains(caps_ind, num_ind, "modifiers= Lock;"));
    CHECK(span_contains(num_ind, scroll_ind, "modifiers= Mod2;"));
    CHECK(!span_contains(num_ind, scroll_ind, "modifiers= NumLock;"));
    CHECK(span_contains(scroll_ind, symbols, "modifiers= Mod3;"));

    printf("test_input_keymap (linux): %d checks passed\n", g_checks);
    return 0;
}
