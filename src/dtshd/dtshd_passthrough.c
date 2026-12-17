/*
 * libHwAudio_dtshd.so replacement for the SoftDCA v2.1.0 ABI (see NOTES.md).
 *
 *   int dca_decoder_process(in, in_size, int *consumed, out_buf, int *out_size0, int *fmt,
 *                           out_buf2, int *out_size1)
 *   out_buf  : PCM carrier (silence), out_size0 bytes, fmt[0]=sample rate, fmt[1]=channels
 *   out_buf2 : IEC61937 burst, out_size1 bytes (wrapper patched: raw ch=8, inner fmt DTS_HD)
 *
 * Both core-only and HD streams use IEC61937-5 type IV bursts on the 8ch HBR link.
 * Burst layout before conversion to S16LE carrier words:
 *   F8 72 4E 1F | Pc=<subtype> 11 | Pd=(12+len padded so (Pd & 0xf)==8)
 *   01 00 00 00 00 00 00 00 FE FE | len(BE16) | DTS core+ext access unit | zero pad
 *
 * Timing is derived from the DTS core header (ETSI TS 102 114):
 *   link rate   : 192000 (48k family) or 176400 (44.1k family)          -> fmt[0]
 *   period      : samples * link*4 / fs  (IEC61937-5 repetition period, 512..8192)
 *   subtype     : log2(period / 512)                                     -> Pc high byte
 *   burst bytes : period * 4    carrier bytes : period
 *
 * Emit one access unit per call. A partial frame can consume input without
 * producing either output. The wrapper does not report buffer capacities.
 */
#include "dtshd_passthrough.h"
#include "dts_stream.h"

#define DTSHD_VER              "v22"
#define PCM_CARRIER_CH         2
#define IEC_PREAMBLE_SIZE      8      /* Pa(2) + Pb(2) + Pc(2) + Pd(2) */
#define IEC_DTSHD_HDR_SIZE     20     /* 8B IEC61937 + 10B DTS-HD start code + 2B len16 */
#define IEC_PD_ALIGN           16     /* (8 + Pd) multiple of 16 -> (Pd & 0xf) == 8 */
#define ANDROID_LOG_INFO       4
#define INIT_LOG_FRAMES        3
#define MAX_LOG_ENTRIES        16

static int g_n;
static int g_log_count;
static int g_last_period;
static int g_last_link;
static int g_fallback_logged;

static NOINLINE void reset_decoder(void)
{
    __atomic_fetch_add(&g_epoch, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&g_n, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_log_count, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_last_period, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_last_link, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_fallback_logged, 0, __ATOMIC_RELAXED);
}

int dca_decoder_init(int a, int b)
{
    (void)a;
    (void)b;
    reset_decoder();
    return 0;
}

int dca_decoder_deinit(void)
{
    reset_decoder();
    return 0;
}

int dca_spdif_write_packet(void *a, void *b)
{
    (void)a;
    (void)b;
    return 0;
}

/* Keep one zeroing loop without a libc or __aeabi_memclr dependency. */
static NOINLINE void zero_buf(uint8_t *dst, int n)
{
    for (int i = 0; i < n; i++)
        dst[i] = 0;
}

/* Copy `n` big-endian bytes into S16LE words (16-bit byte-swap).
 * If `n` is odd, the final lone byte goes into dst[n] (MSB of the final S16LE word)
 * and dst[n - 1] is zeroed, returning the even byte count written (n + 1). */
static NOINLINE int copy_swap16(uint8_t *restrict dst, const uint8_t *restrict src, int n)
{
    int i = 0;
    for (; i + 1 < n; i += 2) {
        dst[i] = src[i + 1];
        dst[i + 1] = src[i];
    }
    if (i < n) {
        dst[i] = 0;
        dst[i + 1] = src[i];
        return n + 1;
    }
    return n;
}

/* Copy `n` S16LE bytes without swapping. If `n` is odd (unpadded odd LE buffer), place the final
 * lone byte in dst[n] (MSB of the final S16LE word) and zero dst[n - 1], returning n + 1. */
static NOINLINE int copy_plain_le(uint8_t *restrict dst, const uint8_t *restrict src, int n)
{
    int even = n & ~1;
    for (int i = 0; i < even; i++)
        dst[i] = src[i];
    if (n & 1) {
        dst[even] = 0;
        dst[even + 1] = src[even];
        return n + 1;
    }
    return n;
}

int dca_decoder_process(const uint8_t *in, int in_size, int *consumed,
                        uint8_t *out_buf, int *out_size0, int *fmt,
                        uint8_t *out_buf2, int *out_size1)
{
    if (out_size0)
        *out_size0 = 0;
    if (out_size1)
        *out_size1 = 0;
    if (!in || in_size <= 0 || !out_buf || !out_buf2 || !out_size0 || !out_size1 || !fmt) {
        if (consumed)
            *consumed = 0;
        return 0;
    }

    struct fragment *fragment = acquire_fragment();
    struct au_info au;
    if (!frame_input(fragment, &in, in_size, &au)) {
        release_fragment(fragment);
        fmt[0] = au.link;
        fmt[1] = PCM_CARRIER_CH;
        if (consumed)
            *consumed = au.consume;
        return au.consume;
    }

    int link = au.link;
    int period = au.period;
    int burst = period * BURST_PER_PERIOD;
    int subtype = __builtin_ctz((unsigned)period) - MIN_PERIOD_SHIFT; /* log2(period / 512) */

    int max_payload = burst - IEC_DTSHD_HDR_SIZE;      /* even, <= BURST_MAX - 20 (32748) */
    int len = au.len;
    int copy_bytes = au.copy_bytes;
    int core_fallback = 0;
    if (len > max_payload) {
        if (au.has_core && au.core_len > 0 && au.core_len <= max_payload) {
            /* Oversized AU (e.g. huge MA ExSS): fall back to core inside this burst while still
             * consuming the whole AU so out_size1 == burst and out_size0 == period stay in lock. */
            len = au.core_len;
            copy_bytes = au.core_copy;
            core_fallback = 1;
        } else {
            len = max_payload;
            copy_bytes = max_payload;
        }
    }
    if (copy_bytes > max_payload)
        copy_bytes = max_payload;

    /* Pd = 12 (10B start code + 2B len16) + len, padded so (Pd & 0xf) == 8.
     * Since burst is a multiple of 16 and len <= burst - 20, 8 + pd <= burst always holds. */
    int pd = ((IEC_DTSHD_HDR_SIZE + len + IEC_PD_ALIGN - 1) & ~(IEC_PD_ALIGN - 1)) - IEC_PREAMBLE_SIZE;

    /* Write the 20-byte IEC61937-5 type IV + DTS-HD header directly in S16LE byte order. */
    uint8_t *s = out_buf2;
    s[0]  = 0x72; s[1]  = 0xF8;                         /* Pa = 0xF872 */
    s[2]  = 0x1F; s[3]  = 0x4E;                         /* Pb = 0x4E1F */
    s[4]  = 0x11; s[5]  = (uint8_t)subtype;             /* Pc = (subtype << 8) | 0x11 */
    s[6]  = (uint8_t)pd; s[7]  = (uint8_t)(pd >> 8);    /* Pd (bytes) */
    s[8]  = 0x00; s[9]  = 0x01;                         /* DTS-HD sync: 01 00 00 00 00 00 00 00 FE FE */
    s[10] = 0x00; s[11] = 0x00;
    s[12] = 0x00; s[13] = 0x00;
    s[14] = 0x00; s[15] = 0x00;
    s[16] = 0xFE; s[17] = 0xFE;
    s[18] = (uint8_t)len; s[19] = (uint8_t)(len >> 8);  /* len16 */

    /* Single-pass copy (+ 16-bit byte-swap for BE only; LE payloads are already S16LE).
     * Because copy_bytes <= max_payload (even), written <= max_payload, so dst_pos <= burst. */
    int written = au.is_le ? copy_plain_le(s + IEC_DTSHD_HDR_SIZE, in + au.off, copy_bytes)
                           : copy_swap16(s + IEC_DTSHD_HDR_SIZE, in + au.off, copy_bytes);
    release_fragment(fragment);
    int dst_pos = IEC_DTSHD_HDR_SIZE + written;

    if (dst_pos < burst)
        zero_buf(s + dst_pos, burst - dst_pos);

    /* PCM carrier silence, same duration as burst. */
    zero_buf(out_buf, period);

    *out_size0 = period;
    *out_size1 = burst;
    fmt[0] = link;
    fmt[1] = PCM_CARRIER_CH;

    int n_seen = __atomic_load_n(&g_n, __ATOMIC_RELAXED);
    int last_p = __atomic_load_n(&g_last_period, __ATOMIC_RELAXED);
    int last_l = __atomic_load_n(&g_last_link, __ATOMIC_RELAXED);
    int need_log = (n_seen < INIT_LOG_FRAMES) || (period != last_p) || (link != last_l) ||
                   (core_fallback && !__atomic_load_n(&g_fallback_logged, __ATOMIC_RELAXED));
    if (need_log) {
        if (__atomic_load_n(&g_log_count, __ATOMIC_RELAXED) < MAX_LOG_ENTRIES &&
            __atomic_fetch_add(&g_log_count, 1, __ATOMIC_RELAXED) < MAX_LOG_ENTRIES) {
            __android_log_print(ANDROID_LOG_INFO, "DtsHdPT",
                                DTSHD_VER " in=%d consume=%d len=%d link=%d period=%d subtype=%d burst=%d pd=%d fb=%d",
                                in_size, au.consume, len, link, period, subtype, burst, pd, core_fallback);
        }
        if (core_fallback)
            __atomic_store_n(&g_fallback_logged, 1, __ATOMIC_RELAXED);
        if (n_seen < INIT_LOG_FRAMES)
            __atomic_fetch_add(&g_n, 1, __ATOMIC_RELAXED);
        if (period != last_p)
            __atomic_store_n(&g_last_period, period, __ATOMIC_RELAXED);
        if (link != last_l)
            __atomic_store_n(&g_last_link, link, __ATOMIC_RELAXED);
    }

    if (consumed)
        *consumed = au.consume;
    return au.consume;
}
