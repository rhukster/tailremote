#include "tr_input_xkb.h"
#include "tr_input.h"

#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

enum {
    TR_XKB_KEY_LEFTCTRL   = 29,
    TR_XKB_KEY_LEFTSHIFT  = 42,
    TR_XKB_KEY_RIGHTSHIFT = 54,
    TR_XKB_KEY_LEFTALT    = 56,
    TR_XKB_KEY_RIGHTCTRL  = 97,
    TR_XKB_KEY_RIGHTALT   = 100,
    TR_XKB_KEY_LEFTMETA   = 125,
    TR_XKB_KEY_RIGHTMETA  = 126,
};

static bool bitset_get(const uint64_t bits[4], uint32_t keycode) {
    if (!bits || keycode >= 256u) {
        return false;
    }
    return (bits[keycode >> 6] & (1ULL << (keycode & 63u))) != 0;
}

static void bitset_set(uint64_t bits[4], uint32_t keycode, bool down) {
    if (!bits || keycode >= 256u) {
        return;
    }
    const uint64_t mask = 1ULL << (keycode & 63u);
    if (down) {
        bits[keycode >> 6] |= mask;
    } else {
        bits[keycode >> 6] &= ~mask;
    }
}

static bool load_xkb_api(tr_xkb_api_t *api) {
    memset(api, 0, sizeof(*api));
    void *h = dlopen("libxkbcommon.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!h) {
        return false;
    }

    api->context_new            = (PFN_xkb_context_new)dlsym(h, "xkb_context_new");
    api->context_unref          = (PFN_xkb_context_unref)dlsym(h, "xkb_context_unref");
    api->context_set_log_level  = (PFN_xkb_context_set_log_level)dlsym(h, "xkb_context_set_log_level");
    api->keymap_new_from_buffer = (PFN_xkb_keymap_new_from_buffer)dlsym(h, "xkb_keymap_new_from_buffer");
    api->keymap_unref           = (PFN_xkb_keymap_unref)dlsym(h, "xkb_keymap_unref");
    api->keymap_num_layouts     = (PFN_xkb_keymap_num_layouts)dlsym(h, "xkb_keymap_num_layouts");
    api->keymap_mod_get_index   = (PFN_xkb_keymap_mod_get_index)dlsym(h, "xkb_keymap_mod_get_index");
    api->state_new              = (PFN_xkb_state_new)dlsym(h, "xkb_state_new");
    api->state_unref            = (PFN_xkb_state_unref)dlsym(h, "xkb_state_unref");
    api->state_update_key       = (PFN_xkb_state_update_key)dlsym(h, "xkb_state_update_key");
    api->state_update_mask      = (PFN_xkb_state_update_mask)dlsym(h, "xkb_state_update_mask");
    api->state_serialize_mods   = (PFN_xkb_state_serialize_mods)dlsym(h, "xkb_state_serialize_mods");
    api->state_serialize_layout = (PFN_xkb_state_serialize_layout)dlsym(h, "xkb_state_serialize_layout");

    if (!api->context_new || !api->context_unref || !api->context_set_log_level ||
        !api->keymap_new_from_buffer || !api->keymap_unref ||
        !api->keymap_num_layouts || !api->keymap_mod_get_index ||
        !api->state_new || !api->state_unref || !api->state_update_key ||
        !api->state_update_mask || !api->state_serialize_mods ||
        !api->state_serialize_layout) {
        dlclose(h);
        memset(api, 0, sizeof(*api));
        return false;
    }

    api->dl_handle = h;
    api->loaded = true;
    return true;
}

static uint32_t mod_mask_by_name(const tr_xkb_api_t *api, struct xkb_keymap *km,
                                 const char *name) {
    xkb_mod_index_t idx = api->keymap_mod_get_index(km, name);
    if (idx == TR_XKB_MOD_INVALID || idx >= 32u) {
        return 0u;
    }
    return 1u << idx;
}

static struct xkb_state *build_state_with_replay(const tr_xkb_t *xkb,
                                                 struct xkb_keymap *km,
                                                 uint32_t locked_mods,
                                                 uint32_t group,
                                                 const uint64_t pressed_keys[4]) {
    struct xkb_state *st = xkb->api.state_new(km);
    if (!st) {
        return NULL;
    }

    if (locked_mods != 0u || group != 0u) {
        (void)xkb->api.state_update_mask(st, 0u, 0u, locked_mods, 0u, 0u, group);
    }

    if (pressed_keys) {
        for (uint32_t kc = 0; kc < 256u; ++kc) {
            if (bitset_get(pressed_keys, kc) && !bitset_get(xkb->lock_keys, kc)) {
                (void)xkb->api.state_update_key(st, kc + 8u, TR_XKB_KEY_DOWN);
            }
        }
    }
    return st;
}

void tr_xkb_init(tr_xkb_t *xkb) {
    if (!xkb) {
        return;
    }
    memset(xkb, 0, sizeof(*xkb));
    xkb->num_layouts = 1u;

    if (load_xkb_api(&xkb->api)) {
        xkb->ctx = xkb->api.context_new(TR_XKB_CONTEXT_NO_FLAGS);
        if (xkb->ctx) {
            xkb->api.context_set_log_level(xkb->ctx, TR_XKB_LOG_LEVEL_CRITICAL);
        }
    }
}

void tr_xkb_destroy(tr_xkb_t *xkb) {
    if (!xkb) {
        return;
    }
    if (xkb->state && xkb->api.state_unref) {
        xkb->api.state_unref(xkb->state);
    }
    if (xkb->keymap && xkb->api.keymap_unref) {
        xkb->api.keymap_unref(xkb->keymap);
    }
    if (xkb->ctx && xkb->api.context_unref) {
        xkb->api.context_unref(xkb->ctx);
    }
    if (xkb->api.dl_handle) {
        dlclose(xkb->api.dl_handle);
    }
    free(xkb->keymap_str);
    free(xkb->uploaded_str);
    memset(xkb, 0, sizeof(*xkb));
}

int tr_xkb_load_keymap(tr_xkb_t *xkb, const char *data, size_t len,
                       const uint64_t pressed_keys[4]) {
    if (!xkb || !data || len == 0 || len > TR_XKB_MAX_KEYMAP_BYTES) {
        return -1;
    }

    const size_t clean_len = strnlen(data, len);
    if (clean_len == 0) {
        return -1;
    }
    for (size_t i = clean_len; i < len; ++i) {
        if (data[i] != '\0') {
            return -1; /* reject embedded NUL */
        }
    }

    if (xkb->uploaded_str && xkb->uploaded_len == clean_len &&
        memcmp(xkb->uploaded_str, data, clean_len) == 0) {
        return 0;
    }
    if (xkb->keymap_str && xkb->keymap_len == clean_len &&
        memcmp(xkb->keymap_str, data, clean_len) == 0) {
        return 0;
    }

    if (!xkb->ctx || !xkb->api.loaded) {
        return -1;
    }

    char *copy = (char *)malloc(clean_len + 1u);
    if (!copy) {
        return -1;
    }
    memcpy(copy, data, clean_len);
    copy[clean_len] = '\0';

    struct xkb_keymap *new_km = xkb->api.keymap_new_from_buffer(
        xkb->ctx, copy, clean_len, TR_XKB_KEYMAP_FORMAT_TEXT_V1,
        TR_XKB_KEYMAP_COMPILE_NO_FLAGS);
    if (!new_km) {
        free(copy);
        return -1;
    }

    uint32_t layouts = xkb->api.keymap_num_layouts(new_km);
    if (layouts == 0u) {
        layouts = 1u;
    }
    const uint32_t new_group = xkb->active_group < layouts ? xkb->active_group : 0u;
    const uint32_t prev_locked = xkb->state
        ? xkb->api.state_serialize_mods(xkb->state, TR_XKB_STATE_MODS_LOCKED)
        : 0u;

    struct xkb_state *new_st = build_state_with_replay(
        xkb, new_km, prev_locked, new_group, pressed_keys);
    if (!new_st) {
        xkb->api.keymap_unref(new_km);
        free(copy);
        return -1;
    }

    if (xkb->state) {
        xkb->api.state_unref(xkb->state);
    }
    if (xkb->keymap) {
        xkb->api.keymap_unref(xkb->keymap);
    }
    xkb->keymap = new_km;
    xkb->state = new_st;
    xkb->num_layouts = layouts;
    xkb->active_group = new_group;
    xkb->shift_mask = mod_mask_by_name(&xkb->api, new_km, "Shift");
    xkb->ctrl_mask  = mod_mask_by_name(&xkb->api, new_km, "Control");
    xkb->mod1_mask  = mod_mask_by_name(&xkb->api, new_km, "Mod1");
    xkb->mod4_mask  = mod_mask_by_name(&xkb->api, new_km, "Mod4");

    free(xkb->keymap_str);
    xkb->keymap_str = copy;
    xkb->keymap_len = clean_len;
    return 1;
}

void tr_xkb_mark_uploaded(tr_xkb_t *xkb) {
    if (!xkb || !xkb->keymap_str || xkb->keymap_len == 0) {
        return;
    }
    if (xkb->uploaded_str && xkb->uploaded_len == xkb->keymap_len &&
        memcmp(xkb->uploaded_str, xkb->keymap_str, xkb->keymap_len) == 0) {
        return;
    }
    char *copy = (char *)malloc(xkb->keymap_len + 1u);
    if (!copy) {
        return;
    }
    memcpy(copy, xkb->keymap_str, xkb->keymap_len + 1u);
    free(xkb->uploaded_str);
    xkb->uploaded_str = copy;
    xkb->uploaded_len = xkb->keymap_len;
}

bool tr_xkb_set_group(tr_xkb_t *xkb, uint32_t group, const uint64_t pressed_keys[4]) {
    if (!xkb) {
        return false;
    }
    const uint32_t max_layouts = xkb->num_layouts > 0u ? xkb->num_layouts : 1u;
    if (group >= max_layouts) {
        group = 0u;
    }
    if (group == xkb->active_group) {
        return false;
    }

    if (xkb->state && xkb->keymap && xkb->api.loaded) {
        const uint32_t prev_locked =
            xkb->api.state_serialize_mods(xkb->state, TR_XKB_STATE_MODS_LOCKED);
        struct xkb_state *new_st = build_state_with_replay(
            xkb, xkb->keymap, prev_locked, group, pressed_keys);
        if (!new_st) {
            return false;
        }
        xkb->api.state_unref(xkb->state);
        xkb->state = new_st;
    }

    xkb->active_group = group;
    return true;
}

void tr_xkb_update_key(tr_xkb_t *xkb, uint32_t evdev_keycode, bool down) {
    if (!xkb || !xkb->state || !xkb->api.loaded || evdev_keycode >= 256u) {
        return;
    }
    const int changed = xkb->api.state_update_key(
        xkb->state, evdev_keycode + 8u, down ? TR_XKB_KEY_DOWN : TR_XKB_KEY_UP);
    if (down) {
        bitset_set(xkb->lock_keys, evdev_keycode,
                   (changed & (int)(TR_XKB_STATE_MODS_LOCKED | TR_XKB_STATE_LAYOUT_LOCKED)) != 0);
    } else {
        bitset_set(xkb->lock_keys, evdev_keycode, false);
    }
    if ((changed & (int)TR_XKB_STATE_LAYOUT_LOCKED) != 0) {
        const uint32_t locked_grp =
            xkb->api.state_serialize_layout(xkb->state, TR_XKB_STATE_LAYOUT_LOCKED);
        if (locked_grp < xkb->num_layouts) {
            xkb->active_group = locked_grp;
        }
    }
}

void tr_xkb_serialize(const tr_xkb_t *xkb, const uint64_t pressed_keys[4],
                      uint8_t hint_mods, bool apply_hints,
                      uint32_t *depressed_out, uint32_t *latched_out,
                      uint32_t *locked_out, uint32_t *group_out) {
    uint32_t dep = 0u;
    uint32_t lat = 0u;
    uint32_t lock = 0u;
    uint32_t grp = xkb ? xkb->active_group : 0u;

    if (xkb && xkb->state && xkb->api.loaded) {
        dep  = xkb->api.state_serialize_mods(xkb->state, TR_XKB_STATE_MODS_DEPRESSED);
        lat  = xkb->api.state_serialize_mods(xkb->state, TR_XKB_STATE_MODS_LATCHED);
        lock = xkb->api.state_serialize_mods(xkb->state, TR_XKB_STATE_MODS_LOCKED);
        grp  = xkb->api.state_serialize_layout(xkb->state, TR_XKB_STATE_LAYOUT_EFFECTIVE);

        if (apply_hints && hint_mods != 0u) {
            const bool shift_held = bitset_get(pressed_keys, TR_XKB_KEY_LEFTSHIFT) ||
                                    bitset_get(pressed_keys, TR_XKB_KEY_RIGHTSHIFT);
            const bool ctrl_held  = bitset_get(pressed_keys, TR_XKB_KEY_LEFTCTRL) ||
                                    bitset_get(pressed_keys, TR_XKB_KEY_RIGHTCTRL);
            const bool ralt_held  = bitset_get(pressed_keys, TR_XKB_KEY_RIGHTALT);
            const bool alt_held   = bitset_get(pressed_keys, TR_XKB_KEY_LEFTALT) || ralt_held;
            const bool meta_held  = bitset_get(pressed_keys, TR_XKB_KEY_LEFTMETA) ||
                                    bitset_get(pressed_keys, TR_XKB_KEY_RIGHTMETA);

            if ((hint_mods & TR_MOD_SHIFT) && !shift_held) {
                dep |= xkb->shift_mask;
            }
            if ((hint_mods & TR_MOD_CTRL) && !ctrl_held && !ralt_held) {
                dep |= xkb->ctrl_mask;
            }
            if ((hint_mods & TR_MOD_ALT) && !alt_held) {
                dep |= xkb->mod1_mask;
            }
            if ((hint_mods & TR_MOD_META) && !meta_held) {
                dep |= xkb->mod4_mask;
            }
        }
    }

    if (depressed_out) *depressed_out = dep;
    if (latched_out)   *latched_out   = lat;
    if (locked_out)    *locked_out    = lock;
    if (group_out)     *group_out     = grp;
}

void tr_xkb_reset_state(tr_xkb_t *xkb) {
    if (!xkb) {
        return;
    }
    memset(xkb->lock_keys, 0, sizeof(xkb->lock_keys));
    if (xkb->keymap && xkb->api.loaded) {
        struct xkb_state *fresh = build_state_with_replay(
            xkb, xkb->keymap, 0u, xkb->active_group, NULL);
        if (fresh) {
            if (xkb->state) {
                xkb->api.state_unref(xkb->state);
            }
            xkb->state = fresh;
        }
    }
}
