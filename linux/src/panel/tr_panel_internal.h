#pragma once

#include "tr_panel_view.h"

#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>

/* Minimal runtime dlopen ABI for libcurl (parallel peer /api/device probing) */
enum {
    TR_CURL_GLOBAL_DEFAULT          = 3,
    TR_CURLOPT_NOSIGNAL             = 99,
    TR_CURLOPT_TIMEOUT_MS           = 155,
    TR_CURLOPT_CONNECTTIMEOUT_MS    = 156,
    TR_CURLOPT_WRITEDATA            = 10001,
    TR_CURLOPT_URL                  = 10002,
    TR_CURLOPT_PROXY                = 10004,
    TR_CURLOPT_PRIVATE              = 10103,
    TR_CURLOPT_WRITEFUNCTION        = 20011,
    TR_CURLINFO_PRIVATE             = 1048597,
    TR_CURLINFO_RESPONSE_CODE       = 2097154,
    TR_CURLINFO_NAMELOOKUP_TIME     = 3145732, /* CURLINFO_DOUBLE (0x300000) + 4 */
    TR_CURLINFO_CONNECT_TIME        = 3145733, /* CURLINFO_DOUBLE (0x300000) + 5 */
    TR_CURLMOPT_MAX_TOTAL_CONNECTIONS = 13,
    TR_CURLMSG_DONE                 = 1,
};

typedef struct {
    int msg;
    void *easy_handle;
    union {
        void *whatever;
        int result;
    } data;
} tr_curl_msg_t;

typedef struct {
    void *h_curl;
    bool loaded;
    int (*global_init)(long flags);
    void *(*easy_init)(void);
    int (*easy_setopt)(void *curl, int option, ...);
    int (*easy_getinfo)(void *curl, int info, ...);
    void (*easy_cleanup)(void *curl);
    void *(*multi_init)(void);
    int (*multi_add_handle)(void *multi, void *easy);
    int (*multi_remove_handle)(void *multi, void *easy);
    int (*multi_perform)(void *multi, int *running_handles);
    int (*multi_poll)(void *multi, void *extra_fds, unsigned int extra_nfds, int timeout_ms, int *numfds);
    tr_curl_msg_t *(*multi_info_read)(void *multi, int *msgs_in_queue);
    int (*multi_cleanup)(void *multi);
    int (*multi_setopt)(void *multi, int option, ...);
} tr_curl_t;

typedef struct {
    struct wl_buffer *buffer;
    uint8_t *data;
    size_t size;
    int phys_w;
    int phys_h;
    bool busy;
} tr_shm_buf_t;

typedef struct {
    struct wl_output *output;
    uint32_t name;
    int scale;
} tr_output_info_t;

typedef struct {
    tr_gfx_t gfx;
    tr_panel_config_t cfg;

    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wl_seat *seat;
    struct wl_pointer *pointer;
    struct wl_keyboard *keyboard;

    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *xdg_toplevel;

    struct wl_cursor_theme *cursor_theme;
    struct wl_surface *cursor_surface;
    uint32_t pointer_enter_serial;
    bool cursor_is_pointer;

    tr_output_info_t outputs[8];
    size_t output_count;
    int scale;

    tr_shm_buf_t bufs[2];
    int width;
    int height;
    bool configured;
    bool running;
    bool dirty;

    /* Input state */
    double ptr_x;
    double ptr_y;
    bool ptr_inside;
    double scroll_y;
    tr_hit_t hovered;
    tr_hit_t pressed;
    uint32_t kbd_mods;

    /* Live Omarchy theme inotify */
    int inotify_fd;
    int wd_current;
    int wd_theme;
    char config_base[PATH_MAX];

    /* UI state */
    tr_omarchy_theme_t theme;
    tr_palette_t pal;
    tr_panel_state_t state;
    tr_layout_t layout;
    int64_t last_refresh_ms;

    /* Async peer discovery (/api/device probing via dlopen libcurl) */
    tr_curl_t curl;
    pthread_t probe_thread;
    pthread_mutex_t probe_mu;
    bool probe_mu_init;
    atomic_bool probe_stop;
    bool probe_thread_active;
    bool probe_done;
    bool probe_has_result;
    tr_panel_peer_t probe_result[TR_TS_MAX_PEERS];
    size_t probe_result_count;
    int64_t next_probe_ms;

    /* Async Wake-on-LAN worker */
    pthread_t wake_thread;
    pthread_mutex_t wake_mu;
    bool wake_mu_init;
    bool wake_thread_active;
    bool wake_done;
    char wake_peer_id[128];
    char wake_peer_dns[256];
    char wake_feedback[96];
    bool wake_is_err;
    int wake_evfd;

    /* Async update launcher worker */
    pthread_t update_thread;
    pthread_mutex_t update_mu;
    bool update_mu_init;
    bool update_thread_active;
    bool update_done;
    char update_toast[96];

    /* Non-blocking wl-copy / AI helper child watchers */
    struct {
        pid_t pid;
        int kind;
        uint32_t gen;
        char peer_id[128];
        int64_t deadline_ms;
    } pending_clips[4];

    struct {
        bool active;
        uint32_t gen;
        bool copy_done;
        bool copy_ok;
        bool term_done;
        bool term_ok;
        char cli[32];
    } pending_ai_fix;
} tr_wl_panel_t;

void tr_panel_start_peer_probe_async(tr_wl_panel_t *p);
void tr_panel_poll_peer_probe_result(tr_wl_panel_t *p);

bool tr_panel_gfx_load(tr_gfx_t *g);
void tr_panel_gfx_unload(tr_gfx_t *g);
bool tr_panel_curl_load(tr_curl_t *c);
void tr_panel_curl_unload(tr_curl_t *c);

void tr_panel_show_toast(tr_wl_panel_t *p, const char *msg, int64_t duration_ms);
void tr_panel_poll_pending_clips(tr_wl_panel_t *p, int64_t now, bool *any_pending);
void tr_panel_cleanup_pending_clips(tr_wl_panel_t *p);
void tr_panel_poll_wake_result(tr_wl_panel_t *p, int64_t now);
void tr_panel_cleanup_wake(tr_wl_panel_t *p);
void tr_panel_poll_update_result(tr_wl_panel_t *p);
void tr_panel_cleanup_update(tr_wl_panel_t *p);
void tr_panel_action_copy_url(tr_wl_panel_t *p);
void tr_panel_action_copy_direct_url(tr_wl_panel_t *p);
void tr_panel_relayout(tr_wl_panel_t *p);
void tr_panel_action_commit_port_edit(tr_wl_panel_t *p);
void tr_panel_handle_click(tr_wl_panel_t *p, tr_hit_t hit);

extern const struct xdg_surface_listener tr_panel_xdg_surface_listener;
extern const struct xdg_toplevel_listener tr_panel_xdg_toplevel_listener;
extern const struct wl_surface_listener tr_panel_surface_listener;
extern const struct wl_registry_listener tr_panel_registry_listener;
void tr_panel_fuzz_step(tr_wl_panel_t *p, uint64_t *rng);
