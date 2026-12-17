#ifndef TEST_DTSHD_FIXTURES_H
#define TEST_DTSHD_FIXTURES_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../src/dtshd/dtshd_passthrough.h"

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
    CHECK(dca_decoder_init(0, 0) == 0); \
    memset(&g_ctx, 0, sizeof(g_ctx)); \
    memset(&g_ctx2, 0, sizeof(g_ctx2)); \
    g_log_calls = 0; \
    fn(); \
    CHECK(dca_decoder_deinit() == 0); \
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

#endif
