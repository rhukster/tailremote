#include "tr_input.h"
#include "input/tr_input_hypr.h"
#include "tr_input_keymap.h"
#include "input/tr_input_xkb.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);  \
            abort();                                                         \
        }                                                                    \
    } while (0)

enum {
    TEST_KEY_LEFTCTRL   = 29,
    TEST_KEY_LEFTSHIFT  = 42,
    TEST_KEY_RIGHTSHIFT = 54,
    TEST_KEY_LEFTALT    = 56,
    TEST_KEY_CAPSLOCK   = 58,
    TEST_KEY_RIGHTALT   = 100,
    TEST_KEY_GRP_TOGGLE = 120,
};

static void set_bit(uint64_t bits[4], uint32_t kc, bool down) {
    uint64_t mask = 1ULL << (kc & 63u);
    if (down) {
        bits[kc >> 6] |= mask;
    } else {
        bits[kc >> 6] &= ~mask;
    }
}

/* ---------- Minimal deterministic mock libxkbcommon for portable tests ---------- */

struct mock_km {
    uint32_t layouts;
    bool azerty_altgr;
};

struct mock_st {
    struct mock_km *km;
    uint32_t shift_count;
    uint32_t ctrl_count;
    uint32_t mod1_count;
    uint32_t mod5_count;
    uint32_t locked_mods;
    uint32_t locked_group;
};

static struct xkb_context *mock_ctx_new(int flags) {
    (void)flags;
    return (struct xkb_context *)0x1;
}
static void mock_ctx_unref(struct xkb_context *c) { (void)c; }
static void mock_ctx_set_log_level(struct xkb_context *c, int l) { (void)c; (void)l; }

static struct xkb_keymap *mock_km_new(struct xkb_context *c, const char *buf,
                                      size_t len, int fmt, int flags) {
    (void)c; (void)fmt; (void)flags;
    if (!buf || len == 0 || strstr(buf, "INVALID") != NULL) {
        return NULL;
    }
    struct mock_km *km = (struct mock_km *)calloc(1, sizeof(*km));
    CHECK(km != NULL);
    km->layouts = strstr(buf, "group2") ? 2u : 1u;
    km->azerty_altgr = strstr(buf, "ISO_Level3_Shift") != NULL;
    return (struct xkb_keymap *)km;
}
static void mock_km_unref(struct xkb_keymap *km) { free(km); }
static xkb_layout_index_t mock_km_num_layouts(struct xkb_keymap *km) {
    return ((struct mock_km *)km)->layouts;
}
static xkb_mod_index_t mock_km_mod_index(struct xkb_keymap *km, const char *name) {
    (void)km;
    if (strcmp(name, "Shift") == 0)   return 0u;
    if (strcmp(name, "Lock") == 0)    return 1u;
    if (strcmp(name, "Control") == 0) return 2u;
    if (strcmp(name, "Mod1") == 0)    return 3u;
    if (strcmp(name, "Mod4") == 0)    return 6u;
    if (strcmp(name, "Mod5") == 0)    return 7u;
    return TR_XKB_MOD_INVALID;
}

static struct xkb_state *mock_st_new(struct xkb_keymap *km) {
    struct mock_st *st = (struct mock_st *)calloc(1, sizeof(*st));
    CHECK(st != NULL);
    st->km = (struct mock_km *)km;
    return (struct xkb_state *)st;
}
static void mock_st_unref(struct xkb_state *st) { free(st); }

static uint32_t mock_depressed(const struct mock_st *st) {
    uint32_t m = 0u;
    if (st->shift_count > 0u) m |= (1u << 0);
    if (st->ctrl_count > 0u)  m |= (1u << 2);
    if (st->mod1_count > 0u)  m |= (1u << 3);
    if (st->mod5_count > 0u)  m |= (1u << 7);
    return m;
}

static int mock_st_update_key(struct xkb_state *s, xkb_keycode_t key, int dir) {
    struct mock_st *st = (struct mock_st *)s;
    const uint32_t ev = key - 8u;
    const bool down = (dir == TR_XKB_KEY_DOWN);
    const uint32_t before_dep = mock_depressed(st);
    const uint32_t before_lock = st->locked_mods;

    if (ev == TEST_KEY_LEFTSHIFT || ev == TEST_KEY_RIGHTSHIFT) {
        if (down) st->shift_count++;
        else if (st->shift_count > 0u) st->shift_count--;
    } else if (ev == TEST_KEY_LEFTCTRL) {
        if (down) st->ctrl_count++;
        else if (st->ctrl_count > 0u) st->ctrl_count--;
    } else if (ev == TEST_KEY_LEFTALT) {
        if (down) st->mod1_count++;
        else if (st->mod1_count > 0u) st->mod1_count--;
    } else if (ev == TEST_KEY_RIGHTALT) {
        if (st->km->azerty_altgr) {
            if (down) st->mod5_count++;
            else if (st->mod5_count > 0u) st->mod5_count--;
        } else {
            if (down) st->mod1_count++;
            else if (st->mod1_count > 0u) st->mod1_count--;
        }
    } else if (ev == TEST_KEY_CAPSLOCK && down) {
        st->locked_mods ^= (1u << 1);
    } else if (ev == TEST_KEY_GRP_TOGGLE && down && st->km->layouts > 1u) {
        st->locked_group = (st->locked_group + 1u) % st->km->layouts;
        return (int)(TR_XKB_STATE_LAYOUT_LOCKED | TR_XKB_STATE_LAYOUT_EFFECTIVE);
    }

    int changed = 0;
    if (mock_depressed(st) != before_dep) changed |= (int)TR_XKB_STATE_MODS_DEPRESSED;
    if (st->locked_mods != before_lock)   changed |= (int)TR_XKB_STATE_MODS_LOCKED;
    return changed;
}

static int mock_st_update_mask(struct xkb_state *s,
                               xkb_mod_mask_t dep, xkb_mod_mask_t lat,
                               xkb_mod_mask_t lock, xkb_layout_index_t ldep,
                               xkb_layout_index_t llat, xkb_layout_index_t llock) {
    (void)dep; (void)lat; (void)ldep; (void)llat;
    struct mock_st *st = (struct mock_st *)s;
    st->locked_mods = lock;
    st->locked_group = llock;
    return (int)(TR_XKB_STATE_MODS_LOCKED | TR_XKB_STATE_LAYOUT_LOCKED);
}

static xkb_mod_mask_t mock_st_serialize_mods(struct xkb_state *s, int comps) {
    struct mock_st *st = (struct mock_st *)s;
    if (comps == (int)TR_XKB_STATE_MODS_DEPRESSED) return mock_depressed(st);
    if (comps == (int)TR_XKB_STATE_MODS_LATCHED)   return 0u;
    if (comps == (int)TR_XKB_STATE_MODS_LOCKED)    return st->locked_mods;
    return 0u;
}

static xkb_layout_index_t mock_st_serialize_layout(struct xkb_state *s, int comps) {
    (void)comps;
    return ((struct mock_st *)s)->locked_group;
}

static void init_mock_xkb(tr_xkb_t *xkb) {
    memset(xkb, 0, sizeof(*xkb));
    xkb->num_layouts = 1u;
    xkb->api.loaded = true;
    xkb->api.context_new = mock_ctx_new;
    xkb->api.context_unref = mock_ctx_unref;
    xkb->api.context_set_log_level = mock_ctx_set_log_level;
    xkb->api.keymap_new_from_buffer = mock_km_new;
    xkb->api.keymap_unref = mock_km_unref;
    xkb->api.keymap_num_layouts = mock_km_num_layouts;
    xkb->api.keymap_mod_get_index = mock_km_mod_index;
    xkb->api.state_new = mock_st_new;
    xkb->api.state_unref = mock_st_unref;
    xkb->api.state_update_key = mock_st_update_key;
    xkb->api.state_update_mask = mock_st_update_mask;
    xkb->api.state_serialize_mods = mock_st_serialize_mods;
    xkb->api.state_serialize_layout = mock_st_serialize_layout;
    xkb->ctx = mock_ctx_new(0);
}

static void test_keymap_bounds_and_dedup(void) {
    /* When libxkbcommon is unavailable, reject custom keymaps so US fallback stays paired */
    tr_xkb_t unloaded;
    memset(&unloaded, 0, sizeof(unloaded));
    const char km_sample[] = "xkb_keymap { /* fr */ }";
    CHECK(tr_xkb_load_keymap(&unloaded, km_sample, sizeof(km_sample), NULL) == -1);
    CHECK(unloaded.keymap_str == NULL);
    tr_xkb_destroy(&unloaded);

    tr_xkb_t xkb;
    init_mock_xkb(&xkb);

    CHECK(tr_xkb_load_keymap(&xkb, NULL, 10, NULL) == -1);
    CHECK(tr_xkb_load_keymap(&xkb, "x", 0, NULL) == -1);
    CHECK(tr_xkb_load_keymap(&xkb, "x", TR_XKB_MAX_KEYMAP_BYTES + 1u, NULL) == -1);

    const char embedded_nul[] = { 'a', 'b', '\0', 'c' };
    CHECK(tr_xkb_load_keymap(&xkb, embedded_nul, sizeof(embedded_nul), NULL) == -1);

    const char km1[] = "xkb_keymap { /* us */ }\0\0";
    CHECK(tr_xkb_load_keymap(&xkb, km1, sizeof(km1), NULL) == 1);
    CHECK(tr_xkb_load_keymap(&xkb, km1, strlen(km1), NULL) == 0);
    CHECK(tr_xkb_load_keymap(&xkb, km1, sizeof(km1), NULL) == 0);

    tr_xkb_mark_uploaded(&xkb);
    CHECK(tr_xkb_load_keymap(&xkb, km1, sizeof(km1), NULL) == 0);

    /* Malformed syntax retains prior valid keymap */
    const char bad[] = "INVALID keymap";
    CHECK(tr_xkb_load_keymap(&xkb, bad, sizeof(bad), NULL) == -1);
    CHECK(xkb.keymap_str != NULL);
    CHECK(strcmp(xkb.keymap_str, "xkb_keymap { /* us */ }") == 0);

    tr_xkb_destroy(&xkb);
}

static void test_altgr_hints_and_dual_shift_rebuild(void) {
    tr_xkb_t xkb;
    init_mock_xkb(&xkb);

    const char km_fr[] = "xkb_keymap { ISO_Level3_Shift group2 }";
    const char km_fr_v2[] = "xkb_keymap { ISO_Level3_Shift group2 /* v2 */ }";
    CHECK(tr_xkb_load_keymap(&xkb, km_fr, sizeof(km_fr), NULL) == 1);
    CHECK(xkb.num_layouts == 2u);

    uint64_t pressed[4] = {0};
    uint32_t dep = 0, lat = 0, lock = 0, grp = 0;

    /* AltRight -> Mod5 without Mod1; Windows Chrome Ctrl+Alt hints suppressed */
    set_bit(pressed, TEST_KEY_RIGHTALT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTALT, true);
    tr_xkb_serialize(&xkb, pressed, TR_MOD_CTRL | TR_MOD_ALT, true, &dep, &lat, &lock, &grp);
    CHECK((dep & (1u << 7)) != 0u);
    CHECK((dep & (1u << 2)) == 0u);
    CHECK((dep & (1u << 3)) == 0u);
    set_bit(pressed, TEST_KEY_RIGHTALT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTALT, false);

    /* Hold BOTH Shift keys + CapsLock across group switch, release Left then Right */
    set_bit(pressed, TEST_KEY_CAPSLOCK, true);
    tr_xkb_update_key(&xkb, TEST_KEY_CAPSLOCK, true);
    set_bit(pressed, TEST_KEY_LEFTSHIFT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_LEFTSHIFT, true);
    set_bit(pressed, TEST_KEY_RIGHTSHIFT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTSHIFT, true);

    CHECK(tr_xkb_set_group(&xkb, 1u, pressed));
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK(grp == 1u);
    CHECK((lock & (1u << 1)) != 0u); /* CapsLock not double-toggled */
    CHECK((dep & (1u << 0)) != 0u);

    set_bit(pressed, TEST_KEY_LEFTSHIFT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_LEFTSHIFT, false);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & (1u << 0)) != 0u); /* ShiftRight still held */

    set_bit(pressed, TEST_KEY_RIGHTSHIFT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTSHIFT, false);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & (1u << 0)) == 0u);

    /* Hold BOTH Shift keys across hot keymap reload, release Right then Left */
    set_bit(pressed, TEST_KEY_CAPSLOCK, false);
    tr_xkb_update_key(&xkb, TEST_KEY_CAPSLOCK, false);
    set_bit(pressed, TEST_KEY_LEFTSHIFT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_LEFTSHIFT, true);
    set_bit(pressed, TEST_KEY_RIGHTSHIFT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTSHIFT, true);

    CHECK(tr_xkb_load_keymap(&xkb, km_fr_v2, sizeof(km_fr_v2), pressed) == 1);
    set_bit(pressed, TEST_KEY_RIGHTSHIFT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTSHIFT, false);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & (1u << 0)) != 0u); /* ShiftLeft still held */
    CHECK(grp == 1u);

    set_bit(pressed, TEST_KEY_LEFTSHIFT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_LEFTSHIFT, false);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & (1u << 0)) == 0u);

    /* Reset state clears locked/depressed while preserving active_group */
    tr_xkb_reset_state(&xkb);
    tr_xkb_serialize(&xkb, NULL, 0u, false, &dep, &lat, &lock, &grp);
    CHECK(dep == 0u && lat == 0u && lock == 0u && grp == 1u);

    /* Out-of-range group clamps to 0 */
    CHECK(tr_xkb_set_group(&xkb, 99u, NULL));
    CHECK(xkb.active_group == 0u);

    /* Key-triggered layout toggle updates active_group, does not re-toggle while held, and survives reset */
    set_bit(pressed, TEST_KEY_GRP_TOGGLE, true);
    tr_xkb_update_key(&xkb, TEST_KEY_GRP_TOGGLE, true);
    CHECK(xkb.active_group == 1u);
    CHECK(tr_xkb_set_group(&xkb, 0u, pressed));
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK(grp == 0u);
    set_bit(pressed, TEST_KEY_GRP_TOGGLE, false);
    tr_xkb_update_key(&xkb, TEST_KEY_GRP_TOGGLE, false);

    tr_xkb_update_key(&xkb, TEST_KEY_GRP_TOGGLE, true);
    tr_xkb_update_key(&xkb, TEST_KEY_GRP_TOGGLE, false);
    CHECK(xkb.active_group == 1u);
    tr_xkb_reset_state(&xkb);
    tr_xkb_serialize(&xkb, NULL, 0u, false, &dep, &lat, &lock, &grp);
    CHECK(grp == 1u);
    CHECK(tr_xkb_set_group(&xkb, 0u, NULL));
    CHECK(xkb.active_group == 0u);

    tr_xkb_destroy(&xkb);
}

static void test_real_libxkbcommon_if_present(void) {
    tr_xkb_t xkb;
    tr_xkb_init(&xkb);
    if (!xkb.api.loaded || !xkb.ctx) {
        tr_xkb_destroy(&xkb);
        return;
    }

    /* Compile embedded US keymap */
    CHECK(tr_xkb_load_keymap(&xkb, k_us_evdev_keymap, sizeof(k_us_evdev_keymap), NULL) == 1);
    CHECK(xkb.state != NULL);
    CHECK(xkb.num_layouts == 1u);

    /* Verify AltRight -> Mod1 on US keymap */
    uint64_t pressed[4] = {0};
    uint32_t dep = 0, lat = 0, lock = 0, grp = 0;
    set_bit(pressed, TEST_KEY_RIGHTALT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTALT, true);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & xkb.mod1_mask) != 0u);
    set_bit(pressed, TEST_KEY_RIGHTALT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTALT, false);

    /* Dual Shift across reload with real libxkbcommon */
    set_bit(pressed, TEST_KEY_LEFTSHIFT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_LEFTSHIFT, true);
    set_bit(pressed, TEST_KEY_RIGHTSHIFT, true);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTSHIFT, true);

    /* Reload modified copy (extra trailing space) */
    size_t len = strlen(k_us_evdev_keymap);
    char *copy = (char *)malloc(len + 2u);
    CHECK(copy != NULL);
    memcpy(copy, k_us_evdev_keymap, len);
    copy[len] = ' ';
    copy[len + 1u] = '\0';
    CHECK(tr_xkb_load_keymap(&xkb, copy, len + 2u, pressed) == 1);
    free(copy);

    set_bit(pressed, TEST_KEY_LEFTSHIFT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_LEFTSHIFT, false);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & xkb.shift_mask) != 0u);

    set_bit(pressed, TEST_KEY_RIGHTSHIFT, false);
    tr_xkb_update_key(&xkb, TEST_KEY_RIGHTSHIFT, false);
    tr_xkb_serialize(&xkb, pressed, 0u, false, &dep, &lat, &lock, &grp);
    CHECK((dep & xkb.shift_mask) == 0u);

    /* Malformed keymap fails and preserves valid state */
    const char bad[] = "not an xkb keymap {";
    CHECK(tr_xkb_load_keymap(&xkb, bad, sizeof(bad), NULL) == -1);
    CHECK(xkb.state != NULL);

    tr_xkb_destroy(&xkb);
}

static void test_hypr_parsing_and_security(void) {
    /* Signature validation */
    CHECK(tr_input_hypr_validate_sig("abc123_1700000000_99"));
    CHECK(!tr_input_hypr_validate_sig(""));
    CHECK(!tr_input_hypr_validate_sig(NULL));
    CHECK(!tr_input_hypr_validate_sig("."));
    CHECK(!tr_input_hypr_validate_sig(".."));
    CHECK(!tr_input_hypr_validate_sig("../foo"));
    CHECK(!tr_input_hypr_validate_sig("a/b"));
    CHECK(!tr_input_hypr_validate_sig("a\\b"));
    CHECK(!tr_input_hypr_validate_sig("a..b"));
    CHECK(!tr_input_hypr_validate_sig("bad sig"));

    /* Devices JSON: prefer main physical keyboard over virtual keyboard */
    const char *json =
        "{\"keyboards\":["
        "{\"name\":\"hl-virtual-keyboard\",\"main\":false,\"active_layout_index\":0},"
        "{\"name\":\"at-translated-set-2-keyboard\",\"main\":true,\"active_layout_index\":1}"
        "]}";
    uint32_t grp = 99u;
    char kbd[64] = {0};
    CHECK(tr_input_hypr_parse_devices_json(json, strlen(json), &grp, kbd, sizeof(kbd)));
    CHECK(grp == 1u);
    CHECK(strcmp(kbd, "at-translated-set-2-keyboard") == 0);

    /* Devices JSON: virtual keyboard marked main:true must NEVER override physical main:false */
    const char *json_virt_main =
        "{\"keyboards\":["
        "{\"name\":\"hl-virtual-keyboard\",\"main\":true,\"active_layout_index\":0},"
        "{\"name\":\"at-translated-set-2-keyboard\",\"main\":false,\"active_layout_index\":2}"
        "]}";
    grp = 99u;
    kbd[0] = '\0';
    CHECK(tr_input_hypr_parse_devices_json(
        json_virt_main, strlen(json_virt_main), &grp, kbd, sizeof(kbd)));
    CHECK(grp == 2u);
    CHECK(strcmp(kbd, "at-translated-set-2-keyboard") == 0);

    /* Devices JSON: only virtual keyboards present returns false */
    const char *json_only_virt =
        "{\"keyboards\":[{\"name\":\"hl-virtual-keyboard\",\"main\":true,\"active_layout_index\":0}]}";
    CHECK(!tr_input_hypr_parse_devices_json(
        json_only_virt, strlen(json_only_virt), &grp, kbd, sizeof(kbd)));

    /* Event line matching */
    CHECK(tr_input_hypr_parse_event_line(
        "activelayout>>at-translated-set-2-keyboard,French", kbd));
    CHECK(!tr_input_hypr_parse_event_line(
        "activelayout>>hl-virtual-keyboard,English (US)", kbd));
    CHECK(!tr_input_hypr_parse_event_line("workspace>>2", kbd));
    CHECK(!tr_input_hypr_parse_event_line("activelayout>>no-comma", kbd));
    CHECK(tr_input_hypr_parse_event_line("activelayout>>usb-kbd,French", ""));
    CHECK(!tr_input_hypr_parse_event_line("activelayout>>hl-virtual-keyboard,US", ""));
}

int main(void) {
    test_keymap_bounds_and_dedup();
    test_altgr_hints_and_dual_shift_rebuild();
    test_real_libxkbcommon_if_present();
    test_hypr_parsing_and_security();
    puts("test_input_xkb: OK");
    return 0;
}
