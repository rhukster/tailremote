#include "../src/host/tr_capture_fit.h"

#include <stdio.h>
#include <stdlib.h>

static int g_checks = 0;

#define CHECK(cond)                                                                      \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(cond)) {                                                                   \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);              \
            exit(1);                                                                     \
        }                                                                                \
    } while (0)

static bool within_budget(uint32_t w, uint32_t h, int fps, const tr_capture_limits_t *lim) {
    if (w < 2u || h < 2u || (w & 1u) != 0u || (h & 1u) != 0u) return false;
    if (lim->max_dimension > 0u && (w > lim->max_dimension || h > lim->max_dimension)) return false;
    int64_t bw = ((int64_t)w + lim->block_size - 1) / lim->block_size;
    int64_t bh = ((int64_t)h + lim->block_size - 1) / lim->block_size;
    int64_t max_sec = lim->max_blocks_per_second / (fps > 0 ? fps : 1);
    int64_t budget = lim->max_blocks_per_frame < max_sec ? lim->max_blocks_per_frame : max_sec;
    return bw * bh <= budget;
}

int main(void) {
    const tr_capture_limits_t h264_52 = tr_capture_fit_resolve_h264("640034");
    const tr_capture_limits_t h264_51 = tr_capture_fit_resolve_h264("640033");
    const tr_capture_limits_t h264_50 = tr_capture_fit_resolve_h264("640032");
    const tr_capture_limits_t h264_42 = tr_capture_fit_resolve_h264("64002a");

    /* Apple 5K H.264 @ 30/60/120 fps */
    int fps_list[] = {30, 60, 120};
    for (size_t i = 0; i < 3; ++i) {
        uint32_t w = 0, h = 0;
        tr_capture_fit_size(5120u, 2880u, fps_list[i], &h264_52, 0u, 0u, &w, &h);
        CHECK(within_budget(w, h, fps_list[i], &h264_52));
        CHECK(w <= 4096u);
        CHECK(w * 9u == h * 16u);
    }

    uint32_t w = 0, h = 0;
    tr_capture_fit_size(5120u, 2880u, 30, &h264_52, 0u, 0u, &w, &h);
    CHECK(w == 4096u && h == 2304u);

    /* 32:9 Super-Ultrawide clamped to <= 4096 width */
    tr_capture_fit_size(5120u, 1440u, 60, &h264_52, 0u, 0u, &w, &h);
    CHECK(w == 4096u && h == 1152u);

    /* Standard resolutions unchanged */
    tr_capture_fit_size(3840u, 2160u, 60, &h264_52, 0u, 0u, &w, &h);
    CHECK(w == 3840u && h == 2160u);
    tr_capture_fit_size(2560u, 1440u, 60, &h264_51, 0u, 0u, &w, &h);
    CHECK(w == 2560u && h == 1440u);
    tr_capture_fit_size(1920u, 1080u, 60, &h264_42, 0u, 0u, &w, &h);
    CHECK(w == 1920u && h == 1080u);

    /* HEVC levels + maxCaptureSize */
    const tr_capture_limits_t hevc_51 = tr_capture_fit_resolve_hevc("level-id=93;profile-id=1", 153);
    CHECK(hevc_51.max_blocks_per_frame == 8912896);
    tr_capture_fit_size(5120u, 2880u, 60, &hevc_51, 0u, 0u, &w, &h);
    CHECK(within_budget(w, h, 60, &hevc_51));
    CHECK(w <= 4096u && w * 9u == h * 16u);

    const tr_capture_limits_t hevc_61 = tr_capture_fit_resolve_hevc("level-id=183;profile-id=1", 0);
    tr_capture_fit_size(5120u, 2880u, 60, &hevc_61, 3840u, 1600u, &w, &h);
    CHECK(w == 2816u && h == 1584u);
    tr_capture_fit_size(5120u, 2880u, 60, &hevc_61, 3840u, 2160u, &w, &h);
    CHECK(w == 3840u && h == 2160u);
    tr_capture_fit_size(5120u, 2880u, 60, &hevc_61, 0u, 0u, &w, &h);
    CHECK(w == 5120u && h == 2880u);

    /* Default H.264 level 5.0 */
    CHECK(h264_50.max_blocks_per_frame == 22080);
    CHECK(tr_capture_fit_resolve_h264("").max_dimension == 4096u);

    /* Small-GCD aspect ratio (e.g. 2940x1912) must not collapse to half resolution */
    tr_capture_fit_size(2940u, 1912u, 30, &h264_50, 0u, 0u, &w, &h);
    CHECK(w >= 2700u && h >= 1750u && within_budget(w, h, 30, &h264_50));

    printf("test_capture_fit (linux): %d checks passed\n", g_checks);
    return 0;
}
