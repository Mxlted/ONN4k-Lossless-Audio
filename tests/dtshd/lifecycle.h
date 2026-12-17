#ifndef TEST_DTSHD_LIFECYCLE_H
#define TEST_DTSHD_LIFECYCLE_H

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

static void test_lifecycle_stubs(void)
{
    CHECK(dca_decoder_init(1, 2) == 0);
    CHECK(dca_decoder_deinit() == 0);
    CHECK(dca_spdif_write_packet(NULL, NULL) == 0);
}

#endif
