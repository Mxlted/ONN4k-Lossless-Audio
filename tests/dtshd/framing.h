#ifndef TEST_DTSHD_FRAMING_H
#define TEST_DTSHD_FRAMING_H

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

static void check_seek_cuts(const uint8_t *old, int prior, const uint8_t *packet, int pad,
                            int header, int size, const uint8_t *le)
{
    for (int cut = 1; cut <= pad + header; cut++) {
        CHECK(dca_decoder_init(0, 0) == 0);
        if (prior) EXPECT_FRAGMENT(old, prior);
        EXPECT_FRAGMENT(packet, cut);
        int left = pad + size - cut;
        EXPECT_BURST(&g_ctx, packet + cut, left, left, TEST_LINK_44K1, 8192, 4, size, le);
        if (g_cur_failed) {
            fprintf(stderr, "size=%d pad=%d prior=%d cut=%d\n", size, pad, prior, cut);
            return;
        }
    }
    CHECK(dca_decoder_init(0, 0) == 0);
    if (prior) EXPECT_FRAGMENT(old, prior);
    for (int i = 0; i < pad + header; i++) EXPECT_FRAGMENT(packet + i, 1);
    EXPECT_BURST(&g_ctx, packet + pad + header, size - header, size - header,
                 TEST_LINK_44K1, 8192, 4, size, le);
}

/* A seek packet may have 1..3 alignment zeros. Splitting its header
 * must give the same burst as an unsplit packet, with or without old data. */
static void check_padded_splits(const uint8_t *be, int size, int header)
{
    uint8_t old[36012], old_le[2012], le[2192], packet[2195] = {0};
    const int prefixes[] = {0, 3, 7, 8, 9, 1006, 2016, 2021};
    build_core_16be(old, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    build_exss_be(old + 2012, 0, 34000, 1);
    swap16_buf(old_le, old, 2012);
    swap16_buf(le, be, size);
    for (int pad = 1; pad <= 3; pad++) {
        memset(packet, 0, pad);
        for (int little = 0; little < 2; little++) {
            memcpy(packet + pad, little ? le : be, size);
            for (size_t j = 0; j < sizeof(prefixes) / sizeof(prefixes[0]); j++) {
                check_seek_cuts(old, prefixes[j], packet, pad, header, size, le);
                if (g_cur_failed) return;
            }
            /* Split the oversized extension header before entering the drain. */
            EXPECT_FRAGMENT(old, 2016);
            EXPECT_BURST(&g_ctx, old + 2016, 984, 984, TEST_LINK_48K, 8192, 4, 2012, old_le);
            EXPECT_FRAGMENT(packet, 10);
            int left = pad + size - 10;
            EXPECT_BURST(&g_ctx, packet + 10, left, left, TEST_LINK_44K1, 8192, 4, size, le);
        }
    }
}

static void test_padded_header_splits(void)
{
    uint8_t raw[2192], packed[2048];
    build_core_16be(raw, 2192, TEST_NBLKS_512, TEST_SFREQ_44K1);
    check_padded_splits(raw, 2192, 10);
    build_core_16be(raw, 1792, TEST_NBLKS_512, TEST_SFREQ_44K1);
    CHECK(pack_14be(packed, raw, 1792) == 2048);
    check_padded_splits(packed, 2048, 12);
}

static void test_zero_tail_is_payload(void)
{
    uint8_t be[2012], le[2012];
    build_core_16be(be, 2012, TEST_NBLKS_512, TEST_SFREQ_48K);
    memset(be + 2006, 0, 6);
    swap16_buf(le, be, sizeof(be));
    /* A speculative zero prefix must not defer the last bytes of an
     * otherwise complete core, even if they arrive one byte at a time. */
    for (int left = 2; left <= 6; left++) {
        EXPECT_FRAGMENT(be, 2012 - left);
        for (int i = 2012 - left; i < 2011; i++) EXPECT_FRAGMENT(be + i, 1);
        EXPECT_BURST(&g_ctx, be + 2011, 1, 1, TEST_LINK_48K, 8192, 4, 2012, le);
        if (g_cur_failed) return;
    }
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

#endif
