/*
 * Unit tests for the host and packaged ARM builds of dtshd_passthrough.c.
 * Compile directly against src/dtshd/dtshd_passthrough.c with ASan + non-recoverable UBSan.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../src/dtshd/dtshd_passthrough.h"

#define TEST_BURST_MAX      32768
#define TEST_PERIOD_DEF     8192
#define TEST_SUBTYPE_DEF    4
#define TEST_IEC_HDR_SIZE   20
#define TEST_MAX_PAYLOAD    (TEST_BURST_MAX - TEST_IEC_HDR_SIZE)
#define TEST_LINK_48K       192000
#define TEST_LINK_44K1      176400
#define TEST_PCM_CH         2
#define TEST_SFREQ_32K      3
#define TEST_SFREQ_44K1     8
#define TEST_SFREQ_48K      13
#define TEST_NBLKS_256      7
#define TEST_NBLKS_512      15
#define TEST_NBLKS_1024     31
#define TEST_INIT_LOGS      3
#define TEST_MAX_LOGS       16
#define TEST_CANARY_LEN     16
#define TEST_POISON_BYTE    0xAA
#define TEST_CANARY_BYTE    0x55
#define TEST_GUARD_PROBE    64

static int g_log_calls = 0;

int __android_log_print(int prio, const char *tag, const char *fmt, ...)
{
    (void)prio;
    (void)tag;
    (void)fmt;
    g_log_calls++;
    return 0;
}

static int g_tests_run = 0;
static int g_tests_failed = 0;
static int g_cur_failed = 0;
static const char *g_cur_test = "";

struct test_ctx {
    uint8_t out0[TEST_PERIOD_DEF + TEST_CANARY_LEN];
    uint8_t out2[TEST_BURST_MAX + TEST_CANARY_LEN];
    int consumed;
    int s0;
    int s1;
    int fmt[2];
};

static struct test_ctx g_ctx;
static struct test_ctx g_ctx2;

/* Record at most one test failure per RUN_TEST without returning early (prevents heap leaks and
 * miscounts when invoked from helpers). Reports caller line when invoked via CHECK_AT. */
#define CHECK_AT(cond, call_line) do { \
    if (!(cond)) { \
        if (!g_cur_failed) { \
            fprintf(stderr, "FAIL [%s] %s:%d (called from line %d): %s\n", \
                    g_cur_test, __FILE__, __LINE__, (call_line), #cond); \
        } \
        g_cur_failed = 1; \
    } \
} while (0)

#define CHECK(cond) CHECK_AT((cond), __LINE__)

#define RUN_TEST(fn) do { \
    g_tests_run++; \
    g_cur_failed = 0; \
    g_cur_test = #fn; \
    dca_decoder_init(0, 0); \
    g_log_calls = 0; \
    fn(); \
    if (g_cur_failed) \
        g_tests_failed++; \
    else \
        printf("  PASS  %s\n", #fn); \
} while (0)

static uint16_t rd16_le(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[1] << 8) | (uint16_t)p[0]);
}

static void poison_outputs(uint8_t *out0, int period, uint8_t *out2, int burst, int fmt[2])
{
    memset(out0, TEST_POISON_BYTE, (size_t)period);
    memset(out0 + period, TEST_CANARY_BYTE, TEST_CANARY_LEN);
    memset(out2, TEST_POISON_BYTE, (size_t)burst);
    memset(out2 + burst, TEST_CANARY_BYTE, TEST_CANARY_LEN);
    fmt[0] = -1;
    fmt[1] = -1;
}

static void write_core_hdr_16be(uint8_t *buf, int ftype, int short_s, int nblks,
                                int fsize, int sfreq, int fixedbit)
{
    buf[0] = 0x7F;
    buf[1] = 0xFE;
    buf[2] = 0x80;
    buf[3] = 0x01;
    uint64_t h = ((uint64_t)(ftype & 1) << 47) |
                 ((uint64_t)(short_s & 0x1F) << 42) |
                 ((uint64_t)0 << 41) |
                 ((uint64_t)(nblks & 0x7F) << 34) |
                 ((uint64_t)(fsize & 0x3FFF) << 20) |
                 ((uint64_t)9 << 14) |
                 ((uint64_t)(sfreq & 0x0F) << 10) |
                 ((uint64_t)0 << 5) |
                 ((uint64_t)(fixedbit & 1) << 4);
    for (int i = 0; i < 6; i++)
        buf[4 + i] = (uint8_t)((h >> (40 - 8 * i)) & 0xFFU);
}

static void build_core_16be(uint8_t *buf, int core_size, int nblks, int sfreq)
{
    write_core_hdr_16be(buf, 1, 31, nblks, core_size - 1, sfreq, 0);
    for (int i = 10; i < core_size; i++)
        buf[i] = (uint8_t)((i * 37 + 11) & 0xFF);
}

static void swap16_buf(uint8_t *dst, const uint8_t *src, int n)
{
    for (int i = 0; i + 1 < n; i += 2) {
        uint8_t a = src[i];
        uint8_t b = src[i + 1];
        dst[i] = b;
        dst[i + 1] = a;
    }
    if (n & 1)
        dst[n - 1] = src[n - 1];
}

static void be_to_s16le(uint8_t *dst, const uint8_t *src, int n)
{
    int even = n & ~1;
    swap16_buf(dst, src, even);
    if (n & 1) {
        dst[even] = 0x00;
        dst[even + 1] = src[even];
    }
}

static int pack_14be(uint8_t *dst, const uint8_t *src_be, int raw_bytes)
{
    int total_bits = raw_bytes * 8;
    int bit_pos = 0;
    int out_pos = 0;
    while (bit_pos < total_bits) {
        uint16_t w = 0;
        for (int b = 0; b < 14; b++) {
            int idx = bit_pos + b;
            uint8_t bit = 0;
            if (idx < total_bits)
                bit = (uint8_t)((src_be[idx >> 3] >> (7 - (idx & 7))) & 1U);
            w = (uint16_t)((w << 1) | bit);
        }
        if (w & 0x2000U)
            w |= 0xC000U;
        dst[out_pos++] = (uint8_t)(w >> 8);
        dst[out_pos++] = (uint8_t)(w & 0xFFU);
        bit_pos += 14;
    }
    return out_pos;
}

static void write_exss_hdr_be(uint8_t *buf, int ext_idx, int hdr_size, int exss_size, int wide)
{
    buf[0] = 0x64;
    buf[1] = 0x58;
    buf[2] = 0x20;
    buf[3] = 0x25;
    uint64_t x = ((uint64_t)0xAB << 40) |
                 ((uint64_t)(ext_idx & 3) << 38) |
                 ((uint64_t)(wide ? 1 : 0) << 37);
    if (wide) {
        x |= ((uint64_t)((hdr_size - 1) & 0xFFF) << 25) |
             ((uint64_t)((exss_size - 1) & 0xFFFFF) << 5);
    } else {
        x |= ((uint64_t)((hdr_size - 1) & 0xFF) << 29) |
             ((uint64_t)((exss_size - 1) & 0xFFFF) << 13);
    }
    for (int i = 0; i < 6; i++)
        buf[4 + i] = (uint8_t)((x >> (40 - 8 * i)) & 0xFFU);
}

static void build_exss_be(uint8_t *buf, int ext_idx, int exss_size, int wide)
{
    write_exss_hdr_be(buf, ext_idx, wide ? 24 : 16, exss_size, wide);
    for (int i = 10; i < exss_size; i++)
        buf[i] = (uint8_t)((i * 53 + 7 + ext_idx) & 0xFF);
}

/* Verify IEC61937-5 Type IV header, fmt[0..1], independent Pd invariants, payload, zero tail,
 * PCM silence, and trailing canaries on both output buffers. */
static void verify_iec_burst_at(const uint8_t *out_buf, int out_size0,
                                const uint8_t *out_buf2, int out_size1,
                                const int fmt[2], int expected_link,
                                int expected_period, int expected_subtype,
                                int expected_len, const uint8_t *expected_s16le_payload,
                                int call_line)
{
    int burst = expected_period * 4;
    CHECK_AT(out_size0 == expected_period, call_line);
    CHECK_AT(out_size1 == burst, call_line);
    CHECK_AT(fmt[0] == expected_link, call_line);
    CHECK_AT(fmt[1] == TEST_PCM_CH, call_line);

    CHECK_AT(rd16_le(out_buf2 + 0) == 0xF872, call_line);
    CHECK_AT(rd16_le(out_buf2 + 2) == 0x4E1F, call_line);
    CHECK_AT(rd16_le(out_buf2 + 4) == (uint16_t)((expected_subtype << 8) | 0x11), call_line);

    int pd = rd16_le(out_buf2 + 6);
    CHECK_AT(pd >= 12 + expected_len, call_line);
    CHECK_AT(pd < 12 + expected_len + 16, call_line);
    CHECK_AT((pd & 0xF) == 8, call_line);
    CHECK_AT(8 + pd <= burst, call_line);

    CHECK_AT(rd16_le(out_buf2 + 8) == 0x0100, call_line);
    CHECK_AT(rd16_le(out_buf2 + 10) == 0x0000, call_line);
    CHECK_AT(rd16_le(out_buf2 + 12) == 0x0000, call_line);
    CHECK_AT(rd16_le(out_buf2 + 14) == 0x0000, call_line);
    CHECK_AT(rd16_le(out_buf2 + 16) == 0xFEFE, call_line);
    CHECK_AT(rd16_le(out_buf2 + 18) == (uint16_t)expected_len, call_line);

    int even_len = (expected_len + 1) & ~1;
    CHECK_AT(memcmp(out_buf2 + TEST_IEC_HDR_SIZE, expected_s16le_payload, (size_t)even_len) == 0,
             call_line);

    for (int i = TEST_IEC_HDR_SIZE + even_len; i < burst; i++)
        CHECK_AT(out_buf2[i] == 0, call_line);

    for (int i = 0; i < expected_period; i++)
        CHECK_AT(out_buf[i] == 0, call_line);

    for (int i = 0; i < TEST_CANARY_LEN; i++) {
        CHECK_AT(out_buf[expected_period + i] == TEST_CANARY_BYTE, call_line);
        CHECK_AT(out_buf2[burst + i] == TEST_CANARY_BYTE, call_line);
    }
}

static void run_and_verify_at(struct test_ctx *c, const uint8_t *in, int in_size,
                              int expected_consume, int expected_link,
                              int expected_period, int expected_subtype,
                              int expected_len, const uint8_t *expected_s16le_payload,
                              int call_line)
{
    int burst = expected_period * 4;
    poison_outputs(c->out0, expected_period, c->out2, burst, c->fmt);
    c->consumed = -1;
    c->s0 = -1;
    c->s1 = -1;
    int ret = dca_decoder_process(in, in_size, &c->consumed,
                                  c->out0, &c->s0, c->fmt, c->out2, &c->s1);
    CHECK_AT(ret == expected_consume && c->consumed == expected_consume, call_line);
    verify_iec_burst_at(c->out0, c->s0, c->out2, c->s1, c->fmt, expected_link,
                        expected_period, expected_subtype, expected_len,
                        expected_s16le_payload, call_line);
}

#define EXPECT_BURST(ctx, in, in_sz, exp_cons, exp_link, exp_per, exp_sub, exp_len, exp_le) \
    run_and_verify_at((ctx), (in), (in_sz), (exp_cons), (exp_link), (exp_per), (exp_sub), \
                      (exp_len), (exp_le), __LINE__)

/* A fragment advances the wrapper without publishing either half of a
 * burst. Verify that neither output buffer was touched, including padding. */
static void expect_fragment_at(const uint8_t *in, int n, int line)
{
    struct test_ctx *c = &g_ctx;
    memset(c->out0, TEST_POISON_BYTE, sizeof(c->out0));
    memset(c->out2, TEST_POISON_BYTE, sizeof(c->out2));
    c->s0 = c->s1 = c->consumed = -1;
    int ret = dca_decoder_process(in, n, &c->consumed, c->out0, &c->s0, c->fmt, c->out2, &c->s1);
    CHECK_AT(ret == n && c->consumed == n, line);
    CHECK_AT(c->s0 == 0 && c->s1 == 0, line);
    for (size_t i = 0; i < sizeof(c->out0); i++)
        CHECK_AT(c->out0[i] == TEST_POISON_BYTE, line);
    for (size_t i = 0; i < sizeof(c->out2); i++)
        CHECK_AT(c->out2[i] == TEST_POISON_BYTE, line);
}

#define EXPECT_FRAGMENT(in, n) expect_fragment_at((in), (n), __LINE__)

static void test_fragmented_dtshd(void)
{
    uint8_t be[8524], le[8524];
    build_core_16be(be, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_exss_be(be + 2012, 0, 6000, 0);
    build_core_16be(be + 8012, 512, TEST_NBLKS_512, TEST_SFREQ_44K1);
    swap16_buf(le, be, sizeof(be));
    /* v2.5 produced two bursts on the 3000 + 5012 split. Include partial
     * syncwords, headers and payloads. Preserve any following complete core. */
    const int cuts[] = {3000, 1, 2, 3, 4, 8, 10, 777, 2011, 2013, 2014, 2015,
                        2016, 2017, 2018, 2021, 2022, 8011};
    for (int little = 0; little <= 1; little++) {
        const uint8_t *in = little ? le : be;
        for (size_t i = 0; i < sizeof(cuts) / sizeof(cuts[0]); i++) {
            int cut = cuts[i];
            EXPECT_FRAGMENT(in, cut);
            EXPECT_BURST(&g_ctx2, in + cut, 8012 - cut, 8012 - cut, TEST_LINK_48K, 8192, 4, 8012, le);
            EXPECT_FRAGMENT(in, cut);
            EXPECT_BURST(&g_ctx, in + cut, 8524 - cut, 8012 - cut, TEST_LINK_48K, 8192, 4, 8012, le);
            EXPECT_BURST(&g_ctx, in + 8012, 512, 512, TEST_LINK_44K1, 8192, 4, 512, le + 8012);
        }
        EXPECT_FRAGMENT(in, 350);
        EXPECT_FRAGMENT(in + 350, 1666);
        EXPECT_FRAGMENT(in + 2016, 2000);
        EXPECT_BURST(&g_ctx, in + 4016, 3996, 3996, TEST_LINK_48K, 8192, 4, 8012, le);
    }
}

static void test_fragment_lifecycle_and_limits(void)
{
    uint8_t in[37000], le[TEST_MAX_PAYLOAD];
    build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_exss_be(in + 2012, 0, TEST_MAX_PAYLOAD - 2012, 1);
    swap16_buf(le, in, TEST_MAX_PAYLOAD);
    EXPECT_FRAGMENT(in, 32000);
    EXPECT_BURST(&g_ctx, in + 32000, 748, 748, TEST_LINK_48K, 8192, 4, TEST_MAX_PAYLOAD, le);

    /* An oversized extension can span several calls. Send the complete core
     * once and discard the rest of that extension, never a second raw burst. */
    build_exss_be(in + 2012, 0, 34000, 1);
    EXPECT_FRAGMENT(in, 2016);
    EXPECT_BURST(&g_ctx, in + 2016, 984, 984, TEST_LINK_48K, 8192, 4, 2012, le);
    EXPECT_FRAGMENT(in + 3000, 33012);
    EXPECT_BURST(&g_ctx, in, 2012, 2012, TEST_LINK_48K, 8192, 4, 2012, le);

    /* Reset on init/deinit, and resynchronize if a new frame replaces an
     * incomplete frame after a seek. Never use the caller's old buffer. */
    build_exss_be(in + 2012, 0, 6000, 1);
    EXPECT_FRAGMENT(in, 3000);
    EXPECT_BURST(&g_ctx, in, 2012, 2012, TEST_LINK_48K, 8192, 4, 2012, le);
    for (int i = 0; i < 2; i++) {
        EXPECT_FRAGMENT(in, 3000);
        if (i) dca_decoder_deinit(); else dca_decoder_init(0, 0);
        uint8_t other[16] = {0};
        EXPECT_BURST(&g_ctx, other, 16, 16, TEST_LINK_48K, 8192, 4, 16, other);
    }
    swap16_buf(le, in, 8012);
    EXPECT_FRAGMENT(in, 3000);
    memset(in, 0, 3000);
    EXPECT_BURST(&g_ctx, in + 3000, 5012, 5012, TEST_LINK_48K, 8192, 4, 8012, le);
}

static void test_fragmented_alignment(void)
{
    uint8_t be[7520], le[7520];
    for (int core = 1005; core < 1008; core++) {
        build_core_16be(be, core, TEST_NBLKS_512, TEST_SFREQ_48K);
        build_exss_be(be + 1008, 0, 6000, 1);
        build_core_16be(be + 7008, 512, TEST_NBLKS_512, TEST_SFREQ_44K1);
        for (int nonzero = 0; nonzero <= 1; nonzero++) {
            memset(be + core, nonzero ? 0xa5 : 0, 1008 - core);
            swap16_buf(le, be, sizeof(be));
            for (int little = 0; little <= 1; little++) {
                const uint8_t *in = little ? le : be;
                /* A complete padded core on its own must still play immediately.
                 * Exercise every incomplete pad and short aligned ExSS header. */
                int copy = little ? (core + 1) & ~1 : core;
                for (int cut = copy + 1; cut < 1018; cut++) {
                    if (cut == 1008) continue;
                    EXPECT_FRAGMENT(in, cut);
                    EXPECT_BURST(&g_ctx, in + cut, 7520 - cut, 7008 - cut, TEST_LINK_48K, 8192, 4, 7008, le);
                    EXPECT_BURST(&g_ctx, in + 7008, 512, 512, TEST_LINK_44K1, 8192, 4, 512, le + 7008);
                }
                if (core == 1006 && !nonzero) {
                    EXPECT_FRAGMENT(in, 1007);
                    EXPECT_BURST(&g_ctx, in + 1007, 6001, 6001, TEST_LINK_48K, 8192, 4, 7008, le);
                }
            }
        }
    }
}

static void test_fragmented_chains(void)
{
    uint8_t be[10012], le[10012];
    build_core_16be(be, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    build_exss_be(be + 2012, 0, 6000, 1);
    for (int idx = 0; idx <= 1; idx++) {
        build_exss_be(be + 8012, idx, 2000, 0);
        swap16_buf(le, be, sizeof(be));
        for (int little = 0; little <= 1; little++) {
            const uint8_t *in = little ? le : be;
            for (int prefix = 1; prefix < (idx ? 10 : 6); prefix++) {
                int cut = 8012 + prefix;
                EXPECT_FRAGMENT(in, cut);
                if (idx) {
                    EXPECT_BURST(&g_ctx, in + cut, 10012 - cut, 10012 - cut, TEST_LINK_44K1, 8192, 4, 10012, le);
                } else {
                    /* Once the next index is known to restart at zero, emit
                     * the previous AU and retain the next prefix losslessly. */
                    EXPECT_BURST(&g_ctx, in + cut, 10012 - cut, 1, TEST_LINK_44K1, 8192, 4, 8012, le);
                    cut++;
                    EXPECT_BURST(&g_ctx, in + cut, 10012 - cut, 10012 - cut, TEST_LINK_48K, 8192, 4, 2000, le + 8012);
                }
            }
        }
    }
}

static void test_seek_to_partial_core(void)
{
    uint8_t old[8012], be[8012], le[8012];
    build_core_16be(old, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_exss_be(old + 2012, 0, 6000, 0);
    build_core_16be(be, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    build_exss_be(be + 2012, 0, 6000, 0);
    be[211] ^= 0x3f;
    be[2800] ^= 0x41;
    swap16_buf(le, be, sizeof(be));
    const int cuts[] = {1, 3, 4, 6, 9, 10, 1024, 2011, 2013};
    for (int little = 0; little <= 1; little++) {
        const uint8_t *in = little ? le : be;
        for (size_t i = 0; i < sizeof(cuts) / sizeof(cuts[0]); i++) {
            int cut = cuts[i];
            EXPECT_FRAGMENT(old, 3000);
            EXPECT_FRAGMENT(in, cut);
            EXPECT_BURST(&g_ctx, in + cut, 8012 - cut, 8012 - cut, TEST_LINK_44K1, 8192, 4, 8012, le);
        }
        EXPECT_FRAGMENT(old, 2016);
        EXPECT_FRAGMENT(in, 1024);
        EXPECT_BURST(&g_ctx, in + 1024, 6988, 6988, TEST_LINK_44K1, 8192, 4, 8012, le);
    }
    uint8_t packed[2048], packed_le[2048];
    build_core_16be(be, 1792, TEST_NBLKS_512, TEST_SFREQ_44K1);
    CHECK(pack_14be(packed, be, 1792) == 2048);
    swap16_buf(packed_le, packed, 2048);
    for (int little = 0; little <= 1; little++) {
        const uint8_t *in = little ? packed_le : packed;
        EXPECT_FRAGMENT(old, 3000);
        EXPECT_FRAGMENT(in, 5);
        EXPECT_FRAGMENT(in + 5, 7);
        EXPECT_BURST(&g_ctx, in + 12, 2036, 2036, TEST_LINK_44K1, 8192, 4, 2048, packed_le);
    }
    /* An invalid core-like sequence at the start of a continuation must
     * not discard the original frame, even across a split syncword. */
    write_core_hdr_16be(old + 3000, 1, 31, 15, 2011, 0, 0);
    swap16_buf(le, old, sizeof(old));
    EXPECT_FRAGMENT(old, 3000);
    EXPECT_FRAGMENT(old + 3000, 4);
    EXPECT_BURST(&g_ctx, old + 3004, 5008, 5008, TEST_LINK_48K, 8192, 4, 8012, le);
}

static void test_seek_across_old_tail(void)
{
    uint8_t old[37000], be[2192], le[2192], old_le[2012];
    build_core_16be(old, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_core_16be(be, 2192, TEST_NBLKS_512, TEST_SFREQ_44K1);
    swap16_buf(le, be, sizeof(be));
    swap16_buf(old_le, old, 2012);
    uint8_t aligned[2195] = {0};
    for (int pad = 1; pad <= 3; pad++) {
        memset(aligned, 0, pad);
        memcpy(aligned + pad, be, sizeof(be));
        EXPECT_FRAGMENT(old, 1006);
        EXPECT_BURST(&g_ctx, aligned, 2192 + pad, 2192 + pad, TEST_LINK_44K1, 8192, 4, 2192, le);
    }
    for (int little = 0; little <= 1; little++) {
        const uint8_t *in = little ? le : be;
        for (int left = 1; left <= 16; left++) {
            for (int prefix = 1; prefix <= 16; prefix++) {
                EXPECT_FRAGMENT(old, 2012 - left);
                EXPECT_FRAGMENT(in, prefix);
                EXPECT_BURST(&g_ctx, in + prefix, 2192 - prefix, 2192 - prefix,
                             TEST_LINK_44K1, 8192, 4, 2192, le);
                if (g_cur_failed) return;
            }
        }
        /* One-byte chunks, an incomplete extension header, and an oversized
         * extension being drained must all allow the same discontinuity. */
        EXPECT_FRAGMENT(old, 2011);
        for (int i = 0; i < 10; i++) EXPECT_FRAGMENT(in + i, 1);
        EXPECT_BURST(&g_ctx, in + 10, 2182, 2182, TEST_LINK_44K1, 8192, 4, 2192, le);
        build_exss_be(old + 2012, 0, 34000, 1);
        EXPECT_FRAGMENT(old, 2016);
        EXPECT_FRAGMENT(in, 4);
        EXPECT_BURST(&g_ctx, in + 4, 2188, 2188, TEST_LINK_44K1, 8192, 4, 2192, le);
        EXPECT_BURST(&g_ctx, old, 3000, 3000, TEST_LINK_48K, 8192, 4, 2012, old_le);
        EXPECT_FRAGMENT(in, 4);
        EXPECT_BURST(&g_ctx, in + 4, 2188, 2188, TEST_LINK_44K1, 8192, 4, 2192, le);
    }
    /* A genuine payload can end with sync bytes. A false probe must
     * preserve both that payload and the first byte of the next frame. */
    memcpy(old + 2008, be, 4);
    swap16_buf(old_le, old, 2012);
    EXPECT_FRAGMENT(old, 2008);
    EXPECT_FRAGMENT(old + 2008, 4);
    EXPECT_BURST(&g_ctx, be, 2192, 1, TEST_LINK_48K, 8192, 4, 2012, old_le);
    EXPECT_BURST(&g_ctx, be + 1, 2191, 2191, TEST_LINK_44K1, 8192, 4, 2192, le);
}

/* Sweep the original single-extension case plus the padded and chained
 * regressions. Exact ends of playable units have no continuation signal. */
static void test_all_detectable_splits(void)
{
    uint8_t be[10012], le[10012];
    struct test_ctx *c = &g_ctx;
    int checked = 0;
    for (int variant = 0; variant < 3; variant++) {
        int core = variant == 1 ? 1006 : 2012;
        int aligned = (core + 3) & ~3;
        int end = aligned + 6000;
        int size = end + (variant == 2 ? 2000 : 0);
        build_core_16be(be, core, TEST_NBLKS_512, TEST_SFREQ_48K);
        memset(be + core, 0, aligned - core);
        build_exss_be(be + aligned, 0, 6000, variant != 0);
        if (size != end)
            build_exss_be(be + end, 1, 2000, 0);
        swap16_buf(le, be, size);
        for (int little = 0; little <= 1; little++) {
            const uint8_t *in = little ? le : be;
            for (int cut = 1; cut < size; cut++) {
                if (cut == core || cut == aligned || cut == end)
                    continue;
                int r = dca_decoder_process(in, cut, &c->consumed, c->out0, &c->s0, c->fmt, c->out2, &c->s1);
                CHECK(r == cut && c->consumed == cut && c->s0 == 0 && c->s1 == 0);
                r = dca_decoder_process(in + cut, size - cut, &c->consumed, c->out0, &c->s0, c->fmt, c->out2, &c->s1);
                CHECK(r == size - cut && c->consumed == r && c->s0 == 8192 && c->s1 == TEST_BURST_MAX);
                CHECK(c->fmt[0] == TEST_LINK_48K && rd16_le(c->out2 + 18) == size);
                CHECK(memcmp(c->out2 + TEST_IEC_HDR_SIZE, le, size) == 0);
                if (g_cur_failed) {
                    fprintf(stderr, "size=%d little=%d cut=%d\n", size, little, cut);
                    return;
                }
                checked++;
            }
        }
    }
    CHECK(checked == 50048);
    printf("  Checked %d split positions across three frames and both byte orders\n", checked);
}

static void check_invalid_call_at(const uint8_t *in, int in_size, int *consumed,
                                  uint8_t *out0, int *s0, int *fmt,
                                  uint8_t *out2, int *s1,
                                  uint8_t *buf0_ref, uint8_t *buf2_ref, int fmt_ref[2],
                                  int call_line)
{
    if (consumed) *consumed = 999;
    if (s0) *s0 = 999;
    if (s1) *s1 = 999;
    memset(buf0_ref, TEST_POISON_BYTE, TEST_GUARD_PROBE);
    memset(buf2_ref, TEST_POISON_BYTE, TEST_GUARD_PROBE);
    fmt_ref[0] = 0x1234;
    fmt_ref[1] = 0x5678;

    CHECK_AT(dca_decoder_process(in, in_size, consumed, out0, s0, fmt, out2, s1) == 0, call_line);
    if (consumed) CHECK_AT(*consumed == 0, call_line);
    if (s0) CHECK_AT(*s0 == 0, call_line);
    if (s1) CHECK_AT(*s1 == 0, call_line);
    CHECK_AT(fmt_ref[0] == 0x1234 && fmt_ref[1] == 0x5678, call_line);
    for (int i = 0; i < TEST_GUARD_PROBE; i++) {
        CHECK_AT(buf0_ref[i] == TEST_POISON_BYTE, call_line);
        CHECK_AT(buf2_ref[i] == TEST_POISON_BYTE, call_line);
    }
}

#define CHECK_INVALID(in, sz, cons, o0, s0_arg, fmt_arg, o2, s1_arg) \
    check_invalid_call_at((in), (sz), (cons), (o0), (s0_arg), (fmt_arg), (o2), (s1_arg), \
                          g_ctx.out0, g_ctx.out2, g_ctx.fmt, __LINE__)

static void test_core_48k_44k1_and_golden_pd(void)
{
    uint8_t in[2012], exp_le[2012];

    /* 48 kHz, 512 samples -> link=192000, period=8192, subtype=4. Golden Pd(2012) = 2024. */
    build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    be_to_s16le(exp_le, in, 2012);
    EXPECT_BURST(&g_ctx, in, 2012, 2012, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2012, exp_le);
    CHECK(rd16_le(g_ctx.out2 + 6) == 2024);

    /* 44.1 kHz, 512 samples -> link=176400, period=8192, subtype=4 */
    build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be_to_s16le(exp_le, in, 2012);
    EXPECT_BURST(&g_ctx, in, 2012, 2012, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2012, exp_le);

    /* 48 kHz, 256 samples -> period=4096, subtype=3, burst=16384. Golden Pd(1006) = 1032. */
    build_core_16be(in, 1006, TEST_NBLKS_256, TEST_SFREQ_48K);
    be_to_s16le(exp_le, in, 1006);
    EXPECT_BURST(&g_ctx, in, 1006, 1006, TEST_LINK_48K, 4096, 3, 1006, exp_le);
    CHECK(rd16_le(g_ctx.out2 + 6) == 1032);
}

static void test_32k_and_oversized_period_44k1(void)
{
    uint8_t in[1024], exp_le[1024];

    /* 32 kHz: valid ETSI core, no integer HBR ratio -> DEF_LINK / DEF_PERIOD */
    build_core_16be(in, 1024, TEST_NBLKS_512, TEST_SFREQ_32K);
    be_to_s16le(exp_le, in, 1024);
    EXPECT_BURST(&g_ctx, in, 1024, 1024, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1024, exp_le);

    /* 44.1 kHz, 1024 samples: period=16384 > 8192 -> DEF_PERIOD while preserving 176400 Hz */
    build_core_16be(in, 1024, TEST_NBLKS_1024, TEST_SFREQ_44K1);
    be_to_s16le(exp_le, in, 1024);
    EXPECT_BURST(&g_ctx, in, 1024, 1024, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1024, exp_le);

    /* 44.1 kHz, non-power-of-2 nblks=5: period=3072 -> DEF_PERIOD, keeps 176400 Hz */
    build_core_16be(in, 512, 5, TEST_SFREQ_44K1);
    be_to_s16le(exp_le, in, 512);
    EXPECT_BURST(&g_ctx, in, 512, 512, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 512, exp_le);
}

static void test_dtshd_ma_core_plus_exss(void)
{
    uint8_t in[16000], in_le[2048], exp_le[16000], next_hdr[10], next_hdr_le[10];

    /* 16-bit ExSS header (bHeaderSizeType=0, nExtSSIndex=0) */
    build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_exss_be(in + 2012, 0, 6000, 0);
    be_to_s16le(exp_le, in, 8012);
    EXPECT_BURST(&g_ctx, in, 8012, 8012, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 8012, exp_le);

    /* 20-bit ExSS (idx=0) + second ExSS (idx=1) + next AU (idx=0): must stop at 10012 */
    build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_exss_be(in + 2012, 0, 5000, 1);
    build_exss_be(in + 7012, 1, 3000, 0);
    build_exss_be(in + 10012, 0, 1500, 0);
    be_to_s16le(exp_le, in, 10012);
    EXPECT_BURST(&g_ctx, in, 11512, 10012, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 10012, exp_le);

    /* Core + ExSS(idx=3) + 6 B prefix of next AU's ExSS(idx=0): must NOT swallow next AU */
    build_core_16be(in, 512, TEST_NBLKS_512, TEST_SFREQ_44K1);
    build_exss_be(in + 512, 3, 500, 0);
    write_exss_hdr_be(next_hdr, 0, 16, 400, 0);
    memcpy(in + 1012, next_hdr, 6);
    be_to_s16le(exp_le, in, 1012);
    EXPECT_BURST(&g_ctx, in, 1018, 1012, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1012, exp_le);

    /* Core + ExSS(idx=0) + 6 B prefix of next AU's ExSS(idx=0) in BE: must NOT swallow next AU */
    build_exss_be(in + 512, 0, 500, 0);
    memcpy(in + 1012, next_hdr, 6);
    be_to_s16le(exp_le, in, 1012);
    EXPECT_BURST(&g_ctx, in, 1018, 1012, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1012, exp_le);

    /* Four bytes cannot distinguish a new AU from a higher-index extension. */
    build_exss_be(in + 1012, 0, 400, 0);
    EXPECT_FRAGMENT(in, 1016);
    EXPECT_BURST(&g_ctx, in + 1016, 396, 1, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1012, exp_le);
    be_to_s16le(exp_le, in + 1012, 400);
    EXPECT_BURST(&g_ctx, in + 1017, 395, 395, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 400, exp_le);

    /* Bare core plus the ExSS sync waits for the extension. */
    build_exss_be(in + 512, 0, 400, 0);
    be_to_s16le(exp_le, in, 912);
    EXPECT_FRAGMENT(in, 516);
    EXPECT_BURST(&g_ctx, in + 516, 396, 396, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 912, exp_le);

    /* LE peek_idx tests with prev_idx == 0:
     *   - 6 B LE prefix with idx=0 (peek_idx <= prev_idx) -> must NOT swallow (consume 1012)
     *   - 6 B LE prefix with idx=1 (peek_idx > prev_idx)  -> consumes truncated tail (consume 1018) */
    build_core_16be(in, 512, TEST_NBLKS_512, TEST_SFREQ_44K1);
    build_exss_be(in + 512, 0, 500, 0);
    be_to_s16le(in_le, in, 1012);
    swap16_buf(next_hdr_le, next_hdr, 6); /* LE idx=0 */
    memcpy(in_le + 1012, next_hdr_le, 6);
    EXPECT_BURST(&g_ctx, in_le, 1018, 1012, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1012, in_le);

    build_exss_be(in + 1012, 1, 400, 0);
    swap16_buf(in_le + 1012, in + 1012, 400);
    EXPECT_FRAGMENT(in_le, 1018);
    EXPECT_BURST(&g_ctx, in_le + 1018, 394, 394, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 1412, in_le);
}

static void test_aligned_core_and_extensions(void)
{
    uint8_t be[8000], le[8000];
    /* The 1006 + 2 + 6000 case used to emit two bursts. Alignment is
     * relative to the start of the core, even after resynchronization. */
    for (int core = 1005; core <= 1008; core++) {
        build_core_16be(be, core, TEST_NBLKS_512, TEST_SFREQ_48K);
        memset(be + core, 0, 1008 - core);
        build_exss_be(be + 1008, 0, 6000, 0);
        build_core_16be(be + 7008, 512, TEST_NBLKS_512, TEST_SFREQ_44K1);
        swap16_buf(le, be, 7520);
        for (int little = 0; little <= 1; little++) {
            const uint8_t *in = little ? le : be;
            EXPECT_BURST(&g_ctx, in, 7008, 7008, TEST_LINK_48K, 8192, 4, 7008, le);
            EXPECT_BURST(&g_ctx, in, 7520, 7008, TEST_LINK_48K, 8192, 4, 7008, le);
            EXPECT_BURST(&g_ctx, in + 7008, 512, 512, TEST_LINK_44K1, 8192, 4, 512, le + 7008);
        }
        memmove(be + 3, be, 7008);
        memset(be, 0x55, 3);
        EXPECT_BURST(&g_ctx, be, 7011, 7011, TEST_LINK_48K, 8192, 4, 7008, le);
    }
    /* Some containers leave nonzero alignment bytes. Only a matching
     * extension sync at the aligned position permits crossing those. */
    build_core_16be(be, 1006, TEST_NBLKS_512, TEST_SFREQ_48K);
    be[1006] = 0xa5;
    be[1007] = 0x5a;
    build_exss_be(be + 1008, 0, 6000, 0);
    swap16_buf(le, be, 7008);
    EXPECT_BURST(&g_ctx, be, 7008, 7008, TEST_LINK_48K, 8192, 4, 7008, le);
    EXPECT_BURST(&g_ctx, le, 7008, 7008, TEST_LINK_48K, 8192, 4, 7008, le);
    EXPECT_BURST(&g_ctx, be, 1008, 1006, TEST_LINK_48K, 8192, 4, 1006, le);
    be[1006] = 0x7f;
    swap16_buf(le, be, 7008);
    EXPECT_FRAGMENT(be, 1007);
    EXPECT_BURST(&g_ctx, be + 1007, 6001, 6001, TEST_LINK_48K, 8192, 4, 7008, le);
    /* Directly adjacent ExSS remains valid. */
    build_exss_be(be + 1006, 0, 6000, 0);
    swap16_buf(le, be, 7006);
    EXPECT_BURST(&g_ctx, be, 7006, 7006, TEST_LINK_48K, 8192, 4, 7006, le);
    EXPECT_BURST(&g_ctx, le, 7006, 7006, TEST_LINK_48K, 8192, 4, 7006, le);
}

static void test_padded_core_consumption(void)
{
    uint8_t be[18000], le[18000];
    build_core_16be(be, 1006, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be[1006] = be[1007] = 0;
    swap16_buf(le, be, 1008);
    EXPECT_BURST(&g_ctx, be, 1008, 1008, TEST_LINK_44K1, 8192, 4, 1006, le);
    EXPECT_BURST(&g_ctx, le, 1008, 1008, TEST_LINK_44K1, 8192, 4, 1006, le);
    build_core_16be(be, 1006, TEST_NBLKS_256, TEST_SFREQ_44K1);
    build_core_16be(be + 1008, 512, TEST_NBLKS_512, TEST_SFREQ_48K);
    swap16_buf(le, be, 1520);
    for (int little = 0; little <= 1; little++) {
        const uint8_t *in = little ? le : be;
        /* Padding belongs to the input, not the core's declared length. */
        EXPECT_BURST(&g_ctx, in, 1008, 1008, TEST_LINK_44K1, 4096, 3, 1006, le);
        EXPECT_BURST(&g_ctx, in, 1520, 1008, TEST_LINK_44K1, 4096, 3, 1006, le);
    }
    build_exss_be(be + 1008, 0, 16000, 1);
    swap16_buf(le, be, 17008);
    /* Truncated and oversized extensions must not create another burst. */
    EXPECT_FRAGMENT(be, 1012);
    EXPECT_BURST(&g_ctx, be + 1012, 15996, 15996, TEST_LINK_44K1, 4096, 3, 1006, le);
    EXPECT_FRAGMENT(le, 1040);
    EXPECT_BURST(&g_ctx, le + 1040, 15968, 15968, TEST_LINK_44K1, 4096, 3, 1006, le);
    EXPECT_BURST(&g_ctx, be, 17008, 17008, TEST_LINK_44K1, 4096, 3, 1006, le);
    EXPECT_BURST(&g_ctx, le, 17008, 17008, TEST_LINK_44K1, 4096, 3, 1006, le);
    /* Different byte order and immediate next core are separate units. */
    memcpy(be + 1008, le + 1008, 16000);
    EXPECT_BURST(&g_ctx, be, 17008, 1008, TEST_LINK_44K1, 4096, 3, 1006, le);
    build_core_16be(be + 1006, 512, TEST_NBLKS_512, TEST_SFREQ_48K);
    EXPECT_BURST(&g_ctx, be, 1518, 1006, TEST_LINK_44K1, 4096, 3, 1006, le);
}

static void test_16le_no_double_swap(void)
{
    uint8_t in_be[2012], in_le[2012];

    build_core_16be(in_be, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be_to_s16le(in_le, in_be, 2012);
    CHECK(in_le[0] == 0xFE && in_le[1] == 0x7F && in_le[2] == 0x01 && in_le[3] == 0x80);

    EXPECT_BURST(&g_ctx,  in_be, 2012, 2012, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2012, in_le);
    EXPECT_BURST(&g_ctx2, in_le, 2012, 2012, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2012, in_le);
    CHECK(memcmp(g_ctx.out2, g_ctx2.out2, TEST_BURST_MAX) == 0);
    CHECK(memcmp(g_ctx.out0, g_ctx2.out0, TEST_PERIOD_DEF) == 0);
}

static void test_14be_and_14le(void)
{
    /* Classic CD-DTS 44.1 kHz, 512 samples, raw_size=1792 -> 14-bit size = 2048 bytes */
    uint8_t raw[1792], in_14be[2048], in_14le[2048];

    build_core_16be(raw, 1792, TEST_NBLKS_512, TEST_SFREQ_44K1);
    int sz14 = pack_14be(in_14be, raw, 1792);
    CHECK(sz14 == 2048);
    CHECK(in_14be[0] == 0x1F && in_14be[1] == 0xFF && in_14be[2] == 0xE8 && in_14be[3] == 0x00);
    swap16_buf(in_14le, in_14be, sz14);
    CHECK(in_14le[0] == 0xFF && in_14le[1] == 0x1F && in_14le[2] == 0x00 && in_14le[3] == 0xE8);

    EXPECT_BURST(&g_ctx,  in_14be, sz14, 2048, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2048, in_14le);
    EXPECT_BURST(&g_ctx2, in_14le, sz14, 2048, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2048, in_14le);
    CHECK(memcmp(g_ctx.out2, g_ctx2.out2, TEST_BURST_MAX) == 0);

    /* Non-multiple-of-7 raw_size (96 bytes -> ceil(96*4/7)*2 = 110 bytes) */
    uint8_t raw_small[96], small_14be[110], small_14le[110];
    build_core_16be(raw_small, 96, TEST_NBLKS_512, TEST_SFREQ_48K);
    int sz_small = pack_14be(small_14be, raw_small, 96);
    CHECK(sz_small == 110);
    swap16_buf(small_14le, small_14be, sz_small);
    EXPECT_BURST(&g_ctx, small_14be, sz_small, 110, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 110, small_14le);

    /* Truncated 8-byte (6..11 B) 14-bit LE core at offset 0: must NOT double-swap! */
    EXPECT_FRAGMENT(in_14le, 8);
    EXPECT_BURST(&g_ctx, in_14le + 8, 2040, 2040, TEST_LINK_44K1, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2048, in_14le);

    /* Reject invalid 14-bit sign-extension in w3 when scanning junk before a real frame */
    uint8_t junk_14[16 + 110];
    memcpy(junk_14, small_14be, 16);
    junk_14[6] ^= 0x80;
    memcpy(junk_14 + 16, small_14be, 110);
    EXPECT_BURST(&g_ctx, junk_14, (int)sizeof(junk_14), (int)sizeof(junk_14),
                 TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 110, small_14le);
}

static void test_standalone_and_truncated_exss(void)
{
    uint8_t ex_be[2400], ex_le[2400];

    /* Two contiguous standalone ExSS substreams in the SAME AU (nExtSSIndex 0 then 1) */
    build_exss_be(ex_be, 0, 1200, 0);
    build_exss_be(ex_be + 1200, 1, 1200, 1);
    be_to_s16le(ex_le, ex_be, 2400);

    EXPECT_BURST(&g_ctx,  ex_be, 2400, 2400, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2400, ex_le);
    EXPECT_BURST(&g_ctx2, ex_le, 2400, 2400, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2400, ex_le);
    CHECK(memcmp(g_ctx.out2, g_ctx2.out2, TEST_BURST_MAX) == 0);

    /* A higher index identifies a continuation even with a split header. */
    uint8_t chain[3000], expected[3000];
    build_exss_be(chain, 0, 1000, 0);
    build_exss_be(chain + 1000, 1, 2000, 0);
    be_to_s16le(expected, chain, 3000);
    EXPECT_FRAGMENT(chain, 1006);
    EXPECT_BURST(&g_ctx, chain + 1006, 1994, 1994, TEST_LINK_48K, 8192, 4, 3000, expected);
    EXPECT_FRAGMENT(chain, 1500);
    EXPECT_BURST(&g_ctx, chain + 1500, 1500, 1500, TEST_LINK_48K, 8192, 4, 3000, expected);

    /* Two SEPARATE 20 KB standalone ExSS AUs (both nExtSSIndex=0): must emit 1 AU per call */
    uint8_t *two_aus = (uint8_t *)malloc(40000);
    uint8_t *exp_au = (uint8_t *)malloc(20000);
    CHECK(two_aus != NULL && exp_au != NULL);
    if (two_aus && exp_au) {
        build_exss_be(two_aus, 0, 20000, 0);
        build_exss_be(two_aus + 20000, 0, 20000, 0);
        two_aus[20000 + 10] ^= 0xFF;
        be_to_s16le(exp_au, two_aus, 20000);
        EXPECT_BURST(&g_ctx, two_aus, 40000, 20000, TEST_LINK_48K, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 20000, exp_au);

        be_to_s16le(exp_au, two_aus + 20000, 20000);
        EXPECT_BURST(&g_ctx, two_aus + 20000, 20000, 20000, TEST_LINK_48K, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 20000, exp_au);
    }
    free(two_aus);
    free(exp_au);

    /* Truncated standalone LE ExSS (declares 2000 B, only 800 B available): must NOT double-swap! */
    uint8_t trunc_be[2000], trunc_le[2000];
    build_exss_be(trunc_be, 0, 2000, 0);
    be_to_s16le(trunc_le, trunc_be, 2000);
    EXPECT_FRAGMENT(trunc_le, 800);
    EXPECT_BURST(&g_ctx, trunc_le + 800, 1200, 1200, TEST_LINK_48K, 8192, 4, 2000, trunc_le);

    /* Very short (6-byte < 10 B) truncated standalone LE ExSS at offset 0: must NOT double-swap! */
    EXPECT_FRAGMENT(trunc_le, 6);
    EXPECT_BURST(&g_ctx, trunc_le + 6, 1994, 1994, TEST_LINK_48K, 8192, 4, 2000, trunc_le);
}

static void test_multi_frame_resync_and_trunc_recovery(void)
{
    uint8_t buf[12000], exp1[2012], exp2[1006];

    /* 100 B leading junk containing all 5 invalid ETSI core header rejection cases:
     *   - offset 4:  FTYPE=1, SHORT=0 (invalid Table 5-2)
     *   - offset 20: SFREQ=0 (invalid Table 5-5)
     *   - offset 36: NBLKS=4 (< 5)
     *   - offset 52: FSIZE=94 (< 95)
     *   - offset 68: FIXEDBIT=1 (must be 0)
     * followed by real frame1 (2012 B, 48k 512s) + frame2 (1006 B, 44.1k 256s, FTYPE=0 termination). */
    memset(buf, 0x99, 100);
    write_core_hdr_16be(buf + 4,  1, 0,  15, 199, TEST_SFREQ_48K, 0);
    write_core_hdr_16be(buf + 20, 1, 31, 15, 199, 0,              0);
    write_core_hdr_16be(buf + 36, 1, 31, 4,  199, TEST_SFREQ_48K, 0);
    write_core_hdr_16be(buf + 52, 1, 31, 15, 94,  TEST_SFREQ_48K, 0);
    write_core_hdr_16be(buf + 68, 1, 31, 15, 199, TEST_SFREQ_48K, 1);
    build_core_16be(buf + 100, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_core_16be(buf + 100 + 2012, 1006, TEST_NBLKS_256, TEST_SFREQ_44K1);
    write_core_hdr_16be(buf + 100 + 2012, 0, 15, TEST_NBLKS_256, 1005, TEST_SFREQ_44K1, 0);
    be_to_s16le(exp1, buf + 100, 2012);
    be_to_s16le(exp2, buf + 100 + 2012, 1006);

    int total_in = 100 + 2012 + 1006;
    EXPECT_BURST(&g_ctx, buf, total_in, 100 + 2012, TEST_LINK_48K, TEST_PERIOD_DEF,
                 TEST_SUBTYPE_DEF, 2012, exp1);
    EXPECT_BURST(&g_ctx, buf + g_ctx.consumed, total_in - g_ctx.consumed, 1006,
                 TEST_LINK_44K1, 4096, 3, 1006, exp2);

    /* Wave 3 recovery test A: false/truncated ExSS at off==0 claiming 50000 B followed by a
     * complete 44.1 kHz core at off==36 -> scan_au must recover the complete core! */
    memset(buf, 0x33, 36);
    write_exss_hdr_be(buf, 0, 16, 50000, 0);
    build_core_16be(buf + 36, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be_to_s16le(exp1, buf + 36, 2012);
    EXPECT_BURST(&g_ctx, buf, 36 + 2012, 36 + 2012, TEST_LINK_44K1, TEST_PERIOD_DEF,
                 TEST_SUBTYPE_DEF, 2012, exp1);

    /* Wave 3 recovery test B: spliced/truncated core at off==0 (claiming 4096 B) followed by a
     * complete 44.1 kHz core at off==100 -> scan_au must recover the complete core! */
    memset(buf, 0x44, 100);
    write_core_hdr_16be(buf, 1, 31, TEST_NBLKS_512, 4095, TEST_SFREQ_48K, 0);
    build_core_16be(buf + 100, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be_to_s16le(exp1, buf + 100, 2012);
    EXPECT_BURST(&g_ctx, buf, 100 + 2012, 100 + 2012, TEST_LINK_44K1, TEST_PERIOD_DEF,
                 TEST_SUBTYPE_DEF, 2012, exp1);

    /* scan_au priority: earlier FRAME_TRUNCATED at off==10 skipped in favor of FRAME_COMPLETE at off==100 */
    memset(buf, 0x22, 100);
    write_core_hdr_16be(buf + 10, 1, 31, TEST_NBLKS_512, 4095, TEST_SFREQ_48K, 0);
    build_core_16be(buf + 100, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be_to_s16le(exp1, buf + 100, 2012);
    EXPECT_BURST(&g_ctx, buf, 100 + 2012, 100 + 2012, TEST_LINK_44K1, TEST_PERIOD_DEF,
                 TEST_SUBTYPE_DEF, 2012, exp1);

    /* Non-zero offset truncated core in scan_au() when no complete AU exists later */
    uint8_t trunc_core[12 + 2012];
    memset(trunc_core, 0x22, 12);
    build_core_16be(trunc_core + 12, 2012, TEST_NBLKS_512, TEST_SFREQ_44K1);
    be_to_s16le(exp1, trunc_core + 12, 2012);
    EXPECT_FRAGMENT(trunc_core, 172);
    EXPECT_BURST(&g_ctx, trunc_core + 172, 1852, 1852, TEST_LINK_44K1, 8192, 4, 2012, exp1);

    /* Non-zero offset truncated LE ExSS in scan_au() when no complete AU exists later */
    uint8_t tmp_ex[500], trunc_le_ex[10 + 500];
    memset(trunc_le_ex, 0x22, 10);
    build_exss_be(tmp_ex, 0, 500, 0);
    be_to_s16le(trunc_le_ex + 10, tmp_ex, 500);
    EXPECT_FRAGMENT(trunc_le_ex, 90);
    EXPECT_BURST(&g_ctx, trunc_le_ex + 90, 420, 420, TEST_LINK_48K, 8192, 4, 500, trunc_le_ex + 10);
}

static void test_oversized_au_core_fallback(void)
{
    uint8_t *in = (uint8_t *)malloc(36012);
    uint8_t *in_le = (uint8_t *)malloc(36012);
    uint8_t exp_core_le[2012];

    CHECK(in != NULL && in_le != NULL);
    if (in && in_le) {
        /* Exact max_payload + 1 (32749 B) boundary triggers core fallback */
        build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
        build_exss_be(in + 2012, 0, (TEST_MAX_PAYLOAD + 1) - 2012, 0);
        be_to_s16le(exp_core_le, in, 2012);
        EXPECT_BURST(&g_ctx, in, TEST_MAX_PAYLOAD + 1, TEST_MAX_PAYLOAD + 1,
                     TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 2012, exp_core_le);

        /* Core (2012 B) + huge wide ExSS (34000 B) = 36012 B */
        build_exss_be(in + 2012, 0, 34000, 1);
        EXPECT_BURST(&g_ctx, in, 36012, 36012, TEST_LINK_48K, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 2012, exp_core_le);

        /* Same oversized AU in 16-bit LE: core fallback must NOT double-swap */
        be_to_s16le(in_le, in, 36012);
        EXPECT_BURST(&g_ctx, in_le, 36012, 36012, TEST_LINK_48K, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 2012, exp_core_le);

        /* Oversized 16-bit LE AU with ODD word-aligned core (501 -> 502 B) + 33000 B LE ExSS */
        uint8_t odd_core_be[501], odd_core_le[502];
        build_core_16be(odd_core_be, 501, TEST_NBLKS_512, TEST_SFREQ_48K);
        odd_core_be[500] = 0xB9;
        be_to_s16le(odd_core_le, odd_core_be, 501);
        memcpy(in_le, odd_core_le, 502);
        build_exss_be(in, 0, 33000, 1);
        be_to_s16le(in_le + 502, in, 33000);
        EXPECT_BURST(&g_ctx, in_le, 502 + 33000, 502 + 33000, TEST_LINK_48K, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 501, odd_core_le);

        /* Core fallback on smaller period=4096 (burst=16384, max_payload=16364) */
        build_core_16be(in, 1006, TEST_NBLKS_256, TEST_SFREQ_44K1);
        build_exss_be(in + 1006, 0, 16000, 0);
        be_to_s16le(exp_core_le, in, 1006);
        EXPECT_BURST(&g_ctx, in, 17006, 17006, TEST_LINK_44K1, 4096, 3, 1006, exp_core_le);
    }
    free(in);
    free(in_le);
}

static void test_max_payload_boundaries_and_clamping(void)
{
    uint8_t *in = (uint8_t *)malloc(TEST_BURST_MAX);
    uint8_t *exp_le = (uint8_t *)malloc(TEST_BURST_MAX);

    CHECK(in != NULL && exp_le != NULL);
    if (in && exp_le) {
        /* Exact max_payload (32748 B even) across Core + all 4 ExSS substreams (idx 0..3) */
        build_core_16be(in, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
        build_exss_be(in + 2012, 0, 5000, 0);
        build_exss_be(in + 7012, 1, 5000, 0);
        build_exss_be(in + 12012, 2, 5000, 0);
        build_exss_be(in + 17012, 3, TEST_MAX_PAYLOAD - 17012, 0);
        be_to_s16le(exp_le, in, TEST_MAX_PAYLOAD);
        EXPECT_BURST(&g_ctx, in, TEST_MAX_PAYLOAD, TEST_MAX_PAYLOAD, TEST_LINK_48K,
                     TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, TEST_MAX_PAYLOAD, exp_le);

        /* Exact max_payload - 1 (32747 B odd): written rounds up to 32748 B, dst_pos == 32768 */
        build_exss_be(in + 17012, 3, (TEST_MAX_PAYLOAD - 1) - 17012, 0);
        be_to_s16le(exp_le, in, TEST_MAX_PAYLOAD - 1);
        EXPECT_BURST(&g_ctx, in, TEST_MAX_PAYLOAD - 1, TEST_MAX_PAYLOAD - 1, TEST_LINK_48K,
                     TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, TEST_MAX_PAYLOAD - 1, exp_le);

        /* Mixed-endianness rejection: BE core (96 B) followed by LE ExSS stops at 96 B */
        build_core_16be(in, 96, TEST_NBLKS_512, TEST_SFREQ_48K);
        uint8_t tmp_ex[12];
        write_exss_hdr_be(tmp_ex, 0, 10, 11, 0);
        tmp_ex[10] = 0xEE;
        swap16_buf(in + 96, tmp_ex, 10);
        in[96 + 10] = 0xEE;
        be_to_s16le(exp_le, in, 96);
        EXPECT_BURST(&g_ctx, in, 107, 96, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 96, exp_le);

        /* Bare core larger than max_payload (period=4096 -> max_payload=16364; max FSIZE=16383 -> 16384 B) */
        build_core_16be(in, 16384, TEST_NBLKS_256, TEST_SFREQ_48K);
        be_to_s16le(exp_le, in, 16364);
        EXPECT_BURST(&g_ctx, in, 16384, 16384, TEST_LINK_48K, 4096, 3, 16364, exp_le);
    }
    free(in);
    free(exp_le);
}

static void test_oversized_coreless_clamped(void)
{
    uint8_t *in = (uint8_t *)malloc(40000);
    uint8_t *exp_le = (uint8_t *)malloc(TEST_MAX_PAYLOAD);

    CHECK(in != NULL && exp_le != NULL);
    if (in && exp_le) {
        for (int i = 0; i < 40000; i++)
            in[i] = (uint8_t)(1 + (i % 30));
        be_to_s16le(exp_le, in, TEST_MAX_PAYLOAD);
        EXPECT_BURST(&g_ctx, in, 40000, 40000, TEST_LINK_48K, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, TEST_MAX_PAYLOAD, exp_le);
    }
    free(in);
    free(exp_le);
}

static void test_odd_payload_length_be_and_le(void)
{
    uint8_t in_be[501], exp_s16le[502], in_le_aligned[502], in_le_unpadded[501];

    build_core_16be(in_be, 501, TEST_NBLKS_512, TEST_SFREQ_48K);
    in_be[500] = 0xD7;
    be_to_s16le(exp_s16le, in_be, 501);
    CHECK(exp_s16le[500] == 0x00 && exp_s16le[501] == 0xD7);

    /* 16-bit BE odd length */
    EXPECT_BURST(&g_ctx, in_be, 501, 501, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 501, exp_s16le);

    /* 16-bit LE word-aligned (502 bytes, final word [0x00, 0xD7]) */
    memcpy(in_le_aligned, exp_s16le, 502);
    EXPECT_BURST(&g_ctx, in_le_aligned, 502, 502, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 501, exp_s16le);
    in_le_aligned[501] = 0xfe;
    EXPECT_BURST(&g_ctx, in_le_aligned, 502, 502, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 501, in_le_aligned);

    /* 16-bit LE unpadded (501 bytes, final lone byte in[500] = 0xD7) */
    swap16_buf(in_le_unpadded, in_be, 500);
    in_le_unpadded[500] = 0xD7;
    EXPECT_BURST(&g_ctx, in_le_unpadded, 501, 501, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 501, exp_s16le);

    /* The last chunk also includes the next core. Its sync doesn't pad
     * the unpadded LE payload, and must be returned intact to the wrapper. */
    uint8_t joined[1013], next[512];
    memcpy(joined, in_le_unpadded, 501);
    build_core_16be(next, 512, TEST_NBLKS_512, TEST_SFREQ_44K1);
    swap16_buf(joined + 501, next, 512);
    EXPECT_FRAGMENT(joined, 230);
    EXPECT_BURST(&g_ctx, joined + 230, 783, 271, TEST_LINK_48K, 8192, 4, 501, exp_s16le);
    EXPECT_BURST(&g_ctx, joined + 501, 512, 512, TEST_LINK_44K1, 8192, 4, 512, joined + 501);
    for (int prefix = 1; prefix < 4; prefix++) {
        EXPECT_BURST(&g_ctx, joined, 501 + prefix, 501, TEST_LINK_48K, 8192, 4, 501, exp_s16le);
        EXPECT_FRAGMENT(joined + 501, prefix);
        EXPECT_BURST(&g_ctx, joined + 501 + prefix, 512 - prefix, 512 - prefix, TEST_LINK_44K1,
                     8192, 4, 512, joined + 501);
    }

    /* Word-aligned odd 16LE core (501 -> 502 B) + odd word-aligned LE ExSS (301 -> 302 B) */
    uint8_t le_chain[502 + 302], ex_odd_be[301];
    memcpy(le_chain, exp_s16le, 502);
    build_exss_be(ex_odd_be, 0, 301, 0);
    ex_odd_be[300] = 0xC3;
    be_to_s16le(le_chain + 502, ex_odd_be, 301);
    EXPECT_BURST(&g_ctx, le_chain, 804, 804, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 803, le_chain);
}

static void test_null_negative_short_and_malformed_inputs(void)
{
    uint8_t in[256], exp_le[256];

    build_core_16be(in, 256, TEST_NBLKS_512, TEST_SFREQ_48K);
    be_to_s16le(exp_le, in, 256);

    /* Negative, zero, and NULL pointer guards (including consumed == NULL on invalid call) */
    CHECK_INVALID(in, 0,   &g_ctx.consumed, g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(in, -42, &g_ctx.consumed, g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(in, 0,   NULL,            g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(NULL, 256, &g_ctx.consumed, g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(in, 256, &g_ctx.consumed, NULL,       &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(in, 256, &g_ctx.consumed, g_ctx.out0, NULL,      g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(in, 256, &g_ctx.consumed, g_ctx.out0, &g_ctx.s0, NULL,      g_ctx.out2, &g_ctx.s1);
    CHECK_INVALID(in, 256, &g_ctx.consumed, g_ctx.out0, &g_ctx.s0, g_ctx.fmt, NULL,       &g_ctx.s1);
    CHECK_INVALID(in, 256, &g_ctx.consumed, g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, NULL);

    /* NULL `consumed` on valid input must succeed cleanly */
    poison_outputs(g_ctx.out0, TEST_PERIOD_DEF, g_ctx.out2, TEST_BURST_MAX, g_ctx.fmt);
    CHECK(dca_decoder_process(in, 256, NULL, g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1) == 256);
    verify_iec_burst_at(g_ctx.out0, g_ctx.s0, g_ctx.out2, g_ctx.s1, g_ctx.fmt,
                        TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, 256, exp_le, __LINE__);

    /* Tiny buffers (in_size = 1, 2, 3 < 4) */
    uint8_t tiny[3] = {0x12, 0x34, 0x56};
    uint8_t tiny_exp[4];
    for (int sz = 1; sz <= 3; sz++) {
        be_to_s16le(tiny_exp, tiny, sz);
        EXPECT_BURST(&g_ctx, tiny, sz, sz, TEST_LINK_48K, TEST_PERIOD_DEF, TEST_SUBTYPE_DEF, sz, tiny_exp);
    }

    /* Short (6-byte < 10 B) truncated 16LE core at offset 0: must NOT double-swap */
    EXPECT_FRAGMENT(exp_le, 6);
    EXPECT_BURST(&g_ctx, exp_le + 6, 250, 250, TEST_LINK_48K, 8192, 4, 256, exp_le);

    /* CVE-2026-64833 style: crafted core claiming 8192 B (fsize=8191) in a 200-byte heap buffer */
    uint8_t *short_buf = (uint8_t *)malloc(200);
    CHECK(short_buf != NULL);
    if (short_buf) {
        build_core_16be(short_buf, 200, TEST_NBLKS_512, TEST_SFREQ_44K1);
        write_core_hdr_16be(short_buf, 1, 31, TEST_NBLKS_512, 8191, TEST_SFREQ_44K1, 0);
        EXPECT_FRAGMENT(short_buf, 200);
    }
    free(short_buf);

    /* Crafted ExSS edge cases following a 128 B 44.1 kHz core */
    uint8_t *bad_ex = (uint8_t *)calloc(256, 1);
    uint8_t core128_exp[128];
    CHECK(bad_ex != NULL);
    if (bad_ex) {
        build_core_16be(bad_ex, 128, TEST_NBLKS_512, TEST_SFREQ_44K1);
        be_to_s16le(core128_exp, bad_ex, 128);

        /* Case A: valid ExSS header claiming 50000 B > 128 B remaining (truncated ExSS tail) */
        write_exss_hdr_be(bad_ex + 128, 0, 16, 50000, 0);
        EXPECT_BURST(&g_ctx, bad_ex, 256, 256, TEST_LINK_44K1, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 128, core128_exp);

        /* Case B: invalid ExSS header with exss_size (12) < hdr_size (24): rejected, stops at 128 */
        write_exss_hdr_be(bad_ex + 128, 0, 24, 12, 0);
        EXPECT_BURST(&g_ctx, bad_ex, 256, 128, TEST_LINK_44K1, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 128, core128_exp);

        /* Case C: invalid ExSS header with hdr_size (4) < min_hdr (9/10): rejected, stops at 128 */
        write_exss_hdr_be(bad_ex + 128, 0, 4, 100, 0);
        EXPECT_BURST(&g_ctx, bad_ex, 256, 128, TEST_LINK_44K1, TEST_PERIOD_DEF,
                     TEST_SUBTYPE_DEF, 128, core128_exp);

        /* Case D: 16LE 44.1 kHz core (128 B) + 6-byte (< 10 B) truncated LE ExSS tail */
        uint8_t core_plus_6[528], ex6_be[400];
        memcpy(core_plus_6, core128_exp, 128);
        build_exss_be(ex6_be, 0, 400, 0);
        swap16_buf(core_plus_6 + 128, ex6_be, 400);
        EXPECT_FRAGMENT(core_plus_6, 134);
        EXPECT_BURST(&g_ctx, core_plus_6 + 134, 394, 394, TEST_LINK_44K1, 8192, 4, 528, core_plus_6);
    }
    free(bad_ex);
}

static void test_log_flood_protection(void)
{
    uint8_t frame_a[96], frame_b[96];

    build_core_16be(frame_a, 96, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_core_16be(frame_b, 96, TEST_NBLKS_256, TEST_SFREQ_44K1);

    /* Steady-state throttling: 10 identical frames log exactly TEST_INIT_LOGS (3) times */
    for (int i = 0; i < 10; i++) {
        CHECK(dca_decoder_process(frame_a, 96, &g_ctx.consumed,
                                  g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1) == 96);
    }
    CHECK(g_log_calls == TEST_INIT_LOGS);

    /* Once-only core_fallback logging: 3 oversized AUs log only once on transition */
    uint8_t *big = (uint8_t *)malloc(36012);
    CHECK(big != NULL);
    if (big) {
        build_core_16be(big, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
        build_exss_be(big + 2012, 0, 34000, 1);
        for (int i = 0; i < 3; i++) {
            CHECK(dca_decoder_process(big, 36012, &g_ctx.consumed,
                                      g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1) == 36012);
        }
        CHECK(g_log_calls == TEST_INIT_LOGS + 1);
    }
    free(big);

    /* Alternating rate/period flips capped strictly at TEST_MAX_LOGS (16) */
    CHECK(dca_decoder_init(0, 0) == 0);
    g_log_calls = 0;
    for (int i = 0; i < 100; i++) {
        const uint8_t *f = (i & 1) ? frame_b : frame_a;
        int ret = dca_decoder_process(f, 96, &g_ctx.consumed,
                                      g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1);
        CHECK(ret == 96 && g_ctx.consumed == 96);
    }
    CHECK(g_log_calls == TEST_MAX_LOGS);

    /* Deinit resets log budget for subsequent session */
    CHECK(dca_decoder_deinit() == 0);
    g_log_calls = 0;
    CHECK(dca_decoder_process(frame_a, 96, &g_ctx.consumed,
                              g_ctx.out0, &g_ctx.s0, g_ctx.fmt, g_ctx.out2, &g_ctx.s1) == 96);
    CHECK(g_log_calls == 1);
}

static void test_unaligned_in_and_out_buffers(void)
{
    uint8_t raw_in[256 + 8], raw_le[256 + 8], exp_le[256];
    uint8_t raw_out0[TEST_PERIOD_DEF + TEST_CANARY_LEN + 8];
    uint8_t raw_out2[TEST_BURST_MAX + TEST_CANARY_LEN + 8];
    int consumed = 0, s0 = 0, s1 = 0, fmt[2];

    for (int align = 0; align < 4; align++) {
        uint8_t *in_be = raw_in + align;
        uint8_t *in_le = raw_le + align;
        uint8_t *o0 = raw_out0 + align;
        uint8_t *o2 = raw_out2 + align;

        build_core_16be(in_be, 256, TEST_NBLKS_512, TEST_SFREQ_48K);
        be_to_s16le(exp_le, in_be, 256);
        memcpy(in_le, exp_le, 256);

        poison_outputs(o0, TEST_PERIOD_DEF, o2, TEST_BURST_MAX, fmt);
        int ret = dca_decoder_process(in_be, 256, &consumed, o0, &s0, fmt, o2, &s1);
        CHECK(ret == 256 && consumed == 256);
        verify_iec_burst_at(o0, s0, o2, s1, fmt, TEST_LINK_48K, TEST_PERIOD_DEF,
                            TEST_SUBTYPE_DEF, 256, exp_le, __LINE__);

        poison_outputs(o0, TEST_PERIOD_DEF, o2, TEST_BURST_MAX, fmt);
        ret = dca_decoder_process(in_le, 256, &consumed, o0, &s0, fmt, o2, &s1);
        CHECK(ret == 256 && consumed == 256);
        verify_iec_burst_at(o0, s0, o2, s1, fmt, TEST_LINK_48K, TEST_PERIOD_DEF,
                            TEST_SUBTYPE_DEF, 256, exp_le, __LINE__);
    }
}

static void test_lifecycle_stubs(void)
{
    CHECK(dca_decoder_init(1, 2) == 0);
    CHECK(dca_decoder_deinit() == 0);
    CHECK(dca_spdif_write_packet(NULL, NULL) == 0);
}

int main(void)
{
    printf("Running dtshd_passthrough unit tests...\n");
    RUN_TEST(test_core_48k_44k1_and_golden_pd);
    RUN_TEST(test_32k_and_oversized_period_44k1);
    RUN_TEST(test_dtshd_ma_core_plus_exss);
    RUN_TEST(test_fragmented_dtshd);
    RUN_TEST(test_fragmented_alignment);
    RUN_TEST(test_fragmented_chains);
    RUN_TEST(test_seek_to_partial_core);
    RUN_TEST(test_seek_across_old_tail);
    RUN_TEST(test_all_detectable_splits);
    RUN_TEST(test_fragment_lifecycle_and_limits);
    RUN_TEST(test_aligned_core_and_extensions);
    RUN_TEST(test_padded_core_consumption);
    RUN_TEST(test_16le_no_double_swap);
    RUN_TEST(test_14be_and_14le);
    RUN_TEST(test_standalone_and_truncated_exss);
    RUN_TEST(test_multi_frame_resync_and_trunc_recovery);
    RUN_TEST(test_oversized_au_core_fallback);
    RUN_TEST(test_max_payload_boundaries_and_clamping);
    RUN_TEST(test_oversized_coreless_clamped);
    RUN_TEST(test_odd_payload_length_be_and_le);
    RUN_TEST(test_null_negative_short_and_malformed_inputs);
    RUN_TEST(test_log_flood_protection);
    RUN_TEST(test_unaligned_in_and_out_buffers);
    RUN_TEST(test_lifecycle_stubs);

    printf("Results: %d/%d tests passed.\n", g_tests_run - g_tests_failed, g_tests_run);
    return g_tests_failed ? 1 : 0;
}
