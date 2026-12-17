#ifndef TEST_DTSHD_BURSTS_H
#define TEST_DTSHD_BURSTS_H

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

#endif
