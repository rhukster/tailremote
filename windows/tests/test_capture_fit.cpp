#include "../host/media/CaptureFit.h"
#include "../host/media/CapturePolicy.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

using namespace tv;

static int g_checks = 0;

#define CHECK(cond)                                                                      \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(cond)) {                                                                   \
            std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);         \
            std::exit(1);                                                                \
        }                                                                                \
    } while (0)

static bool withinBudget(const PixelSize& sz, int fps, const CaptureLimits& lim) {
    if (sz.width < 2 || sz.height < 2 || (sz.width & 1) != 0 || (sz.height & 1) != 0) return false;
    if (lim.maxDimension > 0 && (sz.width > lim.maxDimension || sz.height > lim.maxDimension)) return false;
    const int64_t bw = (static_cast<int64_t>(sz.width) + lim.blockSize - 1) / lim.blockSize;
    const int64_t bh = (static_cast<int64_t>(sz.height) + lim.blockSize - 1) / lim.blockSize;
    const int64_t blocks = bw * bh;
    const int64_t budget = (std::min)(lim.maxBlocksPerFrame, lim.maxBlocksPerSecond / (std::max)(1, fps));
    return blocks <= budget;
}

static void testApple5kH264() {
    const auto l52 = resolveH264Limits("640034");
    const auto l51 = resolveH264Limits("640033");
    const auto l50 = resolveH264Limits("640032");
    CHECK(l52.maxDimension == 4096);
    CHECK(l51.maxDimension == 4096);
    CHECK(l50.maxDimension == 4096);

    for (int fps : {30, 60, 120}) {
        const auto s52 = fittedPixelSize(5120, 2880, fps, l52);
        CHECK(withinBudget(s52, fps, l52));
        CHECK(s52.width <= 4096);
        CHECK(s52.width * 9 == s52.height * 16);

        const auto s51 = fittedPixelSize(5120, 2880, fps, l51);
        CHECK(withinBudget(s51, fps, l51));
        CHECK(s51.width <= 4096);
        CHECK(s51.width * 9 == s51.height * 16);

        const auto s50 = fittedPixelSize(5120, 2880, fps, l50);
        CHECK(withinBudget(s50, fps, l50));
        CHECK(s50.width <= 4096);
        CHECK(s50.width * 9 == s50.height * 16);
    }

    // Level 5.2 @ 30fps fits exact 4096x2304 (36864 MBs)
    CHECK((fittedPixelSize(5120, 2880, 30, l52) == PixelSize{4096, 2304}));
    // Level 5.2 @ 60fps fits exact 16:9 under 34560 MBs and <= 4096
    const auto s52_60 = fittedPixelSize(5120, 2880, 60, l52);
    CHECK(s52_60.width >= 3840 && s52_60.width <= 4096);
    CHECK(s52_60.width * 9 == s52_60.height * 16);

    // Higher or malformed profile-level-id never exceeds 4096 for H.264
    const auto l60 = resolveH264Limits("64003c");
    CHECK(l60.maxDimension == 4096);
    CHECK(fittedPixelSize(5120, 2880, 60, l60).width <= 4096);

    const auto lDef = resolveH264Limits("");
    CHECK(lDef.maxBlocksPerFrame == 22080);
    CHECK(lDef.maxDimension == 4096);
}

static void testApple5kAnd6kHevc() {
    const auto l51 = resolveHevcLimits("level-id=153;profile-id=1");
    const auto l60 = resolveHevcLimits("level-id=180;profile-id=1");
    const auto l61 = resolveHevcLimits("level-id=183;profile-id=1");

    // 5K @ 60fps: L5.1 downscales to <= 4096, exact 16:9; L6.0/L6.1 keeps native 5K
    const auto s51_60 = fittedPixelSize(5120, 2880, 60, l51);
    CHECK(withinBudget(s51_60, 60, l51));
    CHECK(s51_60.width <= 4096);
    CHECK(s51_60.width * 9 == s51_60.height * 16);
    CHECK((fittedPixelSize(5120, 2880, 60, l60) == PixelSize{5120, 2880}));
    CHECK((fittedPixelSize(5120, 2880, 60, l61) == PixelSize{5120, 2880}));

    // Pro Display XDR 6K (6016x3384)
    const auto h264_52 = resolveH264Limits("640034");
    const auto xdrH264 = fittedPixelSize(6016, 3384, 60, h264_52);
    CHECK(withinBudget(xdrH264, 60, h264_52));
    CHECK(xdrH264.width <= 4096);
    CHECK(xdrH264.width * 9 == xdrH264.height * 16);

    const auto xdrHevc51 = fittedPixelSize(6016, 3384, 60, l51);
    CHECK(withinBudget(xdrHevc51, 60, l51));
    CHECK(xdrHevc51.width * 9 == xdrHevc51.height * 16);

    const auto xdrHevc60 = fittedPixelSize(6016, 3384, 60, l60);
    CHECK(withinBudget(xdrHevc60, 60, l60));
    CHECK(xdrHevc60.width < 6016);
    CHECK(xdrHevc60.width * 9 == xdrHevc60.height * 16);

    CHECK((fittedPixelSize(6016, 3384, 60, l61) == PixelSize{6016, 3384}));
}

static void testUltrawideAndStandardResolutions() {
    const auto h264_52 = resolveH264Limits("640034");
    const auto h264_51 = resolveH264Limits("640033");
    const auto h264_42 = resolveH264Limits("64002a");

    // 32:9 Super-Ultrawide (5120x1440) must clamp to <= 4096 width for H.264
    const auto suw = fittedPixelSize(5120, 1440, 60, h264_52);
    CHECK((suw == PixelSize{4096, 1152}));
    CHECK(withinBudget(suw, 60, h264_52));

    // Standard resolutions within limits remain 100% untouched
    CHECK((fittedPixelSize(3840, 2160, 60, h264_52) == PixelSize{3840, 2160}));
    CHECK((fittedPixelSize(2560, 1440, 60, h264_51) == PixelSize{2560, 1440}));
    CHECK((fittedPixelSize(1920, 1080, 60, h264_42) == PixelSize{1920, 1080}));
    CHECK((fittedPixelSize(1920, 1080, 60, h264_52) == PixelSize{1920, 1080}));
}

static void testHevcResolveAndMaxCaptureOverride() {
    const auto clamped = resolveHevcLimits("level-id=93;profile-id=1;tier-flag=0;tx-mode=SRST");
    CHECK(clamped.maxBlocksPerFrame == 983040);
    CHECK((fittedPixelSize(2940, 1912, 60, clamped) == PixelSize{922, 598}));

    const auto upgraded = resolveHevcLimits("level-id=93;profile-id=1;tier-flag=0;tx-mode=SRST", 153);
    CHECK(upgraded.maxBlocksPerFrame == 8912896);
    CHECK(upgraded.maxBlocksPerSecond == 534773760);
    CHECK((fittedPixelSize(2940, 1912, 60, upgraded) == PixelSize{2940, 1912}));

    const auto higherSdp = resolveHevcLimits("level-id=180;profile-id=1", 153);
    CHECK(higherSdp.maxBlocksPerFrame == 35651584);

    const auto invalidClient = resolveHevcLimits("level-id=93;profile-id=1", 999);
    CHECK(invalidClient.maxBlocksPerFrame == 983040);

    const auto missingSdp = resolveHevcLimits("", 123);
    CHECK(missingSdp.maxBlocksPerFrame == 2228224);
    CHECK(missingSdp.maxBlocksPerSecond == 133693440);

    // maxCaptureSize overrides (matching macOS HEVCLimitsTests)
    const auto l61 = resolveHevcLimits("level-id=183;profile-id=1");
    const auto l50 = resolveHevcLimits("level-id=150;profile-id=1");
    CHECK((fittedPixelSize(5120, 2880, 60, l61, 3840, 1600) == PixelSize{2816, 1584}));
    CHECK((fittedPixelSize(5120, 2880, 60, l50, 3840, 1600) == PixelSize{2784, 1566}));
    CHECK((fittedPixelSize(5120, 2880, 60, l61, 3840, 2160) == PixelSize{3840, 2160}));
    CHECK((fittedPixelSize(5120, 2880, 60, l61, 5120, 2880) == PixelSize{5120, 2880}));
    CHECK((fittedPixelSize(2560, 1440, 60, l61, 3840, 2160) == PixelSize{2560, 1440}));
}

static void testSoftwareBgraToNv12Scaled() {
    // 1) 1:1 passthrough matches bgraToNv12Bt709 byte-for-byte
    {
        constexpr int w = 64, h = 48;
        std::vector<uint8_t> src(static_cast<size_t>(w) * h * 4);
        for (int y = 0; y < h; ++y) {
            for (int x = 0; x < w; ++x) {
                size_t idx = (static_cast<size_t>(y) * w + x) * 4;
                src[idx + 0] = static_cast<uint8_t>((x * 3 + y) & 0xFF);
                src[idx + 1] = static_cast<uint8_t>((x + y * 5) & 0xFF);
                src[idx + 2] = static_cast<uint8_t>((x * 7 + y * 2) & 0xFF);
                src[idx + 3] = 255;
            }
        }
        std::vector<uint8_t> ref(static_cast<size_t>(w) * h * 3 / 2, 0);
        std::vector<uint8_t> out(static_cast<size_t>(w) * h * 3 / 2, 0);
        bgraToNv12Bt709(src.data(), w * 4, w, h, ref.data());
        bgraToNv12Bt709Scaled(src.data(), w * 4, w, h, w, h, out.data());
        CHECK(std::memcmp(ref.data(), out.data(), ref.size()) == 0);
    }

    // 2) Downscale (640x360 -> 480x270, 4:3 ratio) solid color + guard bytes + extra stride
    {
        constexpr int srcW = 640, srcH = 360;
        constexpr int dstW = 480, dstH = 270;
        constexpr int srcStride = srcW * 4 + 16; // extra stride padding
        std::vector<uint8_t> src(static_cast<size_t>(srcStride) * srcH, 0);
        // Fill pure BT.709 green-ish / white-ish solid color: R=200, G=100, B=50
        for (int y = 0; y < srcH; ++y) {
            uint8_t* row = src.data() + static_cast<size_t>(y) * srcStride;
            for (int x = 0; x < srcW; ++x) {
                row[x * 4 + 0] = 50;
                row[x * 4 + 1] = 100;
                row[x * 4 + 2] = 200;
                row[x * 4 + 3] = 255;
            }
        }
        const size_t nv12Size = static_cast<size_t>(dstW) * dstH * 3 / 2;
        constexpr size_t kGuard = 64;
        std::vector<uint8_t> buf(nv12Size + 2 * kGuard, 0xA5);
        uint8_t* nv12 = buf.data() + kGuard;
        bgraToNv12Bt709Scaled(src.data(), srcStride, srcW, srcH, dstW, dstH, nv12);

        // Verify guard bytes untouched (no OOB writes)
        for (size_t i = 0; i < kGuard; ++i) {
            CHECK(buf[i] == 0xA5);
            CHECK(buf[kGuard + nv12Size + i] == 0xA5);
        }

        // Expected BT.709 limited-range Y/U/V for R=200, G=100, B=50
        const uint8_t expY = static_cast<uint8_t>(((47 * 200 + 157 * 100 + 16 * 50 + 128) >> 8) + 16);
        const uint8_t expU = static_cast<uint8_t>(((-26 * 200 - 86 * 100 + 112 * 50 + 128) >> 8) + 128);
        const uint8_t expV = static_cast<uint8_t>(((112 * 200 - 102 * 100 - 10 * 50 + 128) >> 8) + 128);

        const size_t yCount = static_cast<size_t>(dstW) * dstH;
        for (size_t i = 0; i < yCount; i += 997) {
            CHECK(nv12[i] == expY);
        }
        CHECK(nv12[0] == expY);
        CHECK(nv12[yCount - 1] == expY);

        const uint8_t* uv = nv12 + yCount;
        const size_t uvCount = yCount / 2;
        for (size_t i = 0; i < uvCount; i += 998) {
            CHECK(uv[i] == expU);
            CHECK(uv[i + 1] == expV);
        }
        CHECK(uv[0] == expU);
        CHECK(uv[1] == expV);
        CHECK(uv[uvCount - 2] == expU);
        CHECK(uv[uvCount - 1] == expV);
    }

    // 3) Spatial accuracy: left half white, right half black -> downscaled preserves halves
    {
        constexpr int srcW = 320, srcH = 180;
        constexpr int dstW = 240, dstH = 136;
        std::vector<uint8_t> src(static_cast<size_t>(srcW) * srcH * 4, 0);
        for (int y = 0; y < srcH; ++y) {
            for (int x = 0; x < srcW / 2; ++x) {
                size_t idx = (static_cast<size_t>(y) * srcW + x) * 4;
                src[idx + 0] = 255;
                src[idx + 1] = 255;
                src[idx + 2] = 255;
                src[idx + 3] = 255;
            }
        }
        std::vector<uint8_t> nv12(static_cast<size_t>(dstW) * dstH * 3 / 2, 0);
        bgraToNv12Bt709Scaled(src.data(), srcW * 4, srcW, srcH, dstW, dstH, nv12.data());
        // Far left pixel should be white (Y=235), far right should be black (Y=16)
        CHECK(nv12[static_cast<size_t>(dstH / 2) * dstW + 4] == 235);
        CHECK(nv12[static_cast<size_t>(dstH / 2) * dstW + (dstW - 5)] == 16);
    }
}

int main() {
    testApple5kH264();
    testApple5kAnd6kHevc();
    testUltrawideAndStandardResolutions();
    testHevcResolveAndMaxCaptureOverride();
    // Small-GCD aspect ratio (e.g. 2940x1912) must not collapse to half resolution
    {
        const auto h264_50 = resolveH264Limits("640032");
        const auto [fw, fh] = fittedPixelSize(2940, 1912, 30, h264_50);
        CHECK(fw >= 2700 && fh >= 1750);
        CHECK((fw % 2) == 0 && (fh % 2) == 0);
    }
    testSoftwareBgraToNv12Scaled();
    std::printf("test_capture_fit: %d checks passed\n", g_checks);
    return 0;
}
