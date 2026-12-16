#include "../../shared/transfer_pacer.h"

#undef NDEBUG
#include <assert.h>

int main(void) {
    assert(!tr_pacer_bitrate_dropped(0, 0));
    assert(!tr_pacer_bitrate_dropped(100000000, 95000001));
    assert(tr_pacer_bitrate_dropped(100000000, 95000000));

    tr_pacer_clock_t clock = {0};
    const uint64_t start = 10000000000ULL;
    const uint64_t second = 1000000000ULL;
    const uint64_t chunk = 65536;
    uint64_t cap = tr_pacer_congest(&clock, 0, start);
    assert(cap == 2 * 1024 * 1024);
    assert(tr_pacer_congest(&clock, cap, start + second / 2 - 1) == cap);
    cap = tr_pacer_congest(&clock, cap, start + second / 2);
    assert(cap == 1024 * 1024);

    const uint64_t last = start + second;
    cap = tr_pacer_congest(&clock, cap, last);
    assert(cap == 512 * 1024);
    assert(tr_pacer_reserve(&clock, &cap, last, chunk) == last + 105000000);
    assert(tr_pacer_reserve(&clock, &cap, last, chunk) == last + 230000000);

    tr_pacer_reserve(&clock, &cap, last + 2 * second - 1, chunk);
    assert(cap == 512 * 1024);
    tr_pacer_reserve(&clock, &cap, last + 2 * second, chunk);
    assert(cap == 768 * 1024);
    assert(tr_pacer_reserve(&clock, &cap, last + 60 * second, chunk) == 0);
    assert(cap == 0);
    return 0;
}
