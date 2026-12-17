/*
 * v20 libHwAudio_dtshd.so replacement - follows the STOCK SoftDCA v2.1.0 ABI (see NOTES.md).
 *
 *   int dca_decoder_process(in, in_size, int *consumed, out_buf, int *out_size0, int *fmt,
 *                           out_buf2, int *out_size1)
 *   out_buf  : PCM carrier (silence), out_size0 bytes, fmt[0]=sample rate, fmt[1]=channels
 *   out_buf2 : IEC61937 burst, out_size1 bytes (wrapper patched: raw ch=8, inner fmt DTS_HD)
 *
 * Every DTS stream (core-only, 96/24, DTS-HD MA, DTS:X, 16-bit BE/LE, 14-bit BE/LE, standalone
 * ExSS) is sent as an IEC61937-5 DTS-HD (type IV) burst on the 8ch HBR link, S16LE carrier words:
 *   F8 72 4E 1F | Pc=<subtype> 11 | Pd=(12+len padded so (Pd & 0xf)==8)
 *   01 00 00 00 00 00 00 00 FE FE | len(BE16) | DTS core+ext access unit | zero pad
 *   (header and big-endian payload words 16-bit byte-swapped into S16LE; little-endian payload
 *    words are already S16LE and copied without double-swapping).
 *
 * Timing is derived from the DTS core header (ETSI TS 102 114):
 *   link rate   : 192000 (48k family) or 176400 (44.1k family)          -> fmt[0]
 *   period      : samples * link*4 / fs  (IEC61937-5 repetition period, 512..8192)
 *   subtype     : log2(period / 512)                                     -> Pc high byte
 *   burst bytes : period * 4    carrier bytes : period
 * Pd is padded so (Pd & 0xf) == 8, as ffmpeg's spdif muxer does ("needed with some receivers").
 *
 * Framing and bounds:
 *   - Strictly caps output bursts at BURST_MAX (32768 B) until libamladecs out_buf2 capacity is
 *     verified on-device, eliminating heap-overflow risk.
 *   - Oversized AU core fallback (matching ffmpeg spdif_header_dts4): when core+ExSS exceeds
 *     burst - 20, packs the core alone inside a single burst while consuming the full AU so
 *     out_size1 == burst and out_size0 == period never desync.
 *   - AU framing: validates the core, optional 4-byte alignment and same-endianness ExSS substreams
 *     with strictly increasing nExtSSIndex (Table 7-1), consuming one AU per call when multiple
 *     AUs share a buffer. A recognized partial frame advances the input and defers both outputs.
 *   - Supports 16-bit BE/LE (including odd-length word-aligned or unpadded LE), 14-bit BE/LE,
 *     and standalone ExSS (BE/LE) without double-swapping LE payloads.
 *   - Full null/bounds validation, atomic rate-limited logging, strict-aliasing-clean zeroing.
 */
#include "dtshd_passthrough.h"

#define DTSHD_VER              "v20"
#define BURST_MAX              32768  /* strict 32 KB ceiling; out_buf2 > 32 KB is unverified */
#define BURST_PER_PERIOD       4      /* 4 bytes per IEC 60958 frame */
#define HBR_IEC_FRAME_MULT     4      /* 8 HBR channels / 2 ch per IEC 60958 frame (768k/192k) */
#define DTS_SAMPLES_PER_BLOCK  32     /* ETSI TS 102 114 s5.3.1: 32 PCM samples per block */
#define MIN_PERIOD_SHIFT       9      /* log2(512) for IEC 61937-5 subtype 0 */
#define MIN_PERIOD             (1 << MIN_PERIOD_SHIFT)
#define DEF_PERIOD             8192   /* 512 samples @ 48 kHz -> subtype 4 */
#define LINK_48K               192000
#define LINK_44K1              176400
#define DEF_LINK               LINK_48K
#define PCM_CARRIER_CH         2
#define IEC_PREAMBLE_SIZE      8      /* Pa(2) + Pb(2) + Pc(2) + Pd(2) */
#define IEC_DTSHD_HDR_SIZE     20     /* 8B IEC61937 + 10B DTS-HD start code + 2B len16 */
#define IEC_PD_ALIGN           16     /* (8 + Pd) multiple of 16 -> (Pd & 0xf) == 8 */
#define DTS_SYNC_LEN           4
#define DTS_14B_SYNC_LEN       6      /* 4B sync + 2B word 2 carrying bits 28..31 */
#define DTS_CORE_HDR_16B       10     /* 4B sync + 6B core header */
#define DTS_CORE_HDR_14B       12     /* 4B sync + 8B (4x14-bit words) core header */
#define DTS_EXSS_IDX_LEN       6      /* bytes needed to read nExtSSIndex (bits 40..41) */
#define DTS_EXSS_MIN_HDR_NARROW 9     /* ETSI TS 102 114 Table 7-1: 67 bits */
#define DTS_EXSS_MIN_HDR_WIDE  10     /* ETSI TS 102 114 Table 7-1: 75 bits */
#define DTS_EXSS_HDR_BYTES     10     /* 10 bytes cover both narrow and wide ExSS headers */
#define DTS_EXSS_MAX_IDX       3      /* 2-bit nExtSSIndex range 0..3 */
#define DTS_CORE_NORMAL_SHORT  31     /* ETSI TS 102 114 Table 5-2: SHORT == 31 when FTYPE == 1 */
#define DTS_CORE_MIN_NBLKS     5      /* ETSI TS 102 114 s5.3.1: NBLKS >= 5 */
#define DTS_CORE_MIN_SIZE      96     /* ETSI TS 102 114 s5.3.1: FSIZE >= 95 */
#define ANDROID_LOG_INFO       4
#define INIT_LOG_FRAMES        3
#define MAX_LOG_ENTRIES        16

/* Single source of truth for all 6 syncword first bytes (shared by detect_sync & sync_lead_mask). */
#define SYNC_16BE_0            0x7FU
#define SYNC_16LE_0            0xFEU
#define SYNC_14BE_0            0x1FU
#define SYNC_14LE_0            0xFFU
#define SYNC_EXBE_0            0x64U
#define SYNC_EXLE_0            0x58U

#define LEAD_BIT(b, row)       (((b) >> 3) == (row) ? (uint8_t)(1U << ((b) & 7U)) : 0U)
#define LEAD_ROW(row)          ((uint8_t)(LEAD_BIT(SYNC_16BE_0, (row)) | LEAD_BIT(SYNC_16LE_0, (row)) | \
                                          LEAD_BIT(SYNC_14BE_0, (row)) | LEAD_BIT(SYNC_14LE_0, (row)) | \
                                          LEAD_BIT(SYNC_EXBE_0, (row)) | LEAD_BIT(SYNC_EXLE_0, (row))))

/* ETSI TS 102 114 Table 5-5 valid SFREQ codes: 1..3 (8/16/32k), 6..8 (11/22/44.1k), 11..13 (12/24/48k) */
#define SFREQ_VALID_MASK       0x39CEU

#define NOINLINE               __attribute__((noinline))

enum dts_fmt {
    DTS_FMT_NONE = 0,
    DTS_FMT_16BE,
    DTS_FMT_16LE,
    DTS_FMT_14BE,
    DTS_FMT_14LE,
    DTS_FMT_EXSS_BE,
    DTS_FMT_EXSS_LE
};

enum frame_status {
    FRAME_INVALID   = -1,
    FRAME_TRUNCATED =  0,
    FRAME_COMPLETE  =  1
};

struct au_info {
    int off;          /* start offset in `in` */
    int len;          /* payload byte length to declare in len16 */
    int copy_bytes;   /* exact bytes to copy from `in` (>= len; len+1 for word-aligned odd 16LE) */
    int consume;      /* total bytes consumed from `in` */
    int link;         /* HBR link rate (192000 or 176400) */
    int period;       /* IEC 61937-5 repetition period (512..8192, power of 2) */
    int core_len;     /* core payload length (for oversized-AU core fallback) */
    int core_copy;    /* core copy bytes (for oversized-AU core fallback) */
    int has_core;     /* 1 if core_len/core_copy are valid */
    int is_le;        /* 1 if payload is already in S16LE byte order */
    int missing;      /* bytes still needed for this header or declared frame */
    int lookahead;    /* complete payload waiting on possible padding or another extension */
};

/* SoftDCA has no stream handle. Keep one bounded carry between calls.
 * Lifecycle changes invalidate it even if a process call is still finishing. */
struct fragment {
    /* The extra header holds speculative bytes plus one progress byte.
     * It does not increase the maximum payload or output burst. */
    uint8_t data[BURST_MAX + DTS_CORE_HDR_14B];
    int size;
    int needed;       /* minimum new bytes before another parse is useful */
    int link;
    int skip;         /* unconsumed tail of an oversized extension */
    int start;        /* prefix of next AU retained behind a burst being emitted */
    int lookahead;
    int probe;        /* uncommitted core prefix stored immediately after size */
    unsigned epoch;
};
static struct fragment g_fragment;
static unsigned g_epoch;
static int g_busy;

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

/* DTS core SFREQ code -> HBR link rate and link/fs ratio (0 = no integer HBR mapping, e.g. 32 kHz).
 * Table instead of division: the lib is built -nostdlib, so there is no __aeabi_idiv. */
static const int sfreq_link[16] = {
    0, 0, 0, 0, 0, 0, LINK_44K1, LINK_44K1, LINK_44K1, 0, 0, LINK_48K, LINK_48K, LINK_48K, 0, 0
};
static const uint8_t sfreq_ratio[16] = {  /* 11025 22050 44100 | 12000 24000 48000 */
    0, 0, 0, 0, 0, 0, 16, 8, 4, 0, 0, 16, 8, 4, 0, 0
};

/* 256-bit prefilter table derived at compile time from SYNC_*_0 constants. */
static const uint8_t sync_lead_mask[32] = {
    LEAD_ROW(0),  LEAD_ROW(1),  LEAD_ROW(2),  LEAD_ROW(3),
    LEAD_ROW(4),  LEAD_ROW(5),  LEAD_ROW(6),  LEAD_ROW(7),
    LEAD_ROW(8),  LEAD_ROW(9),  LEAD_ROW(10), LEAD_ROW(11),
    LEAD_ROW(12), LEAD_ROW(13), LEAD_ROW(14), LEAD_ROW(15),
    LEAD_ROW(16), LEAD_ROW(17), LEAD_ROW(18), LEAD_ROW(19),
    LEAD_ROW(20), LEAD_ROW(21), LEAD_ROW(22), LEAD_ROW(23),
    LEAD_ROW(24), LEAD_ROW(25), LEAD_ROW(26), LEAD_ROW(27),
    LEAD_ROW(28), LEAD_ROW(29), LEAD_ROW(30), LEAD_ROW(31)
};

/* Exact floor(x / 7) without division (valid for all x <= 100,000,000; avoids __aeabi_uidiv). */
static uint32_t div7_u32(uint32_t x)
{
    return (uint32_t)(((uint64_t)x * 0x24924925ULL) >> 32);
}

static uint16_t rd16_stream(const uint8_t *p, int is_le)
{
    if (!is_le)
        return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
    return (uint16_t)(((uint16_t)p[1] << 8) | (uint16_t)p[0]);
}

/* Read 6 bytes at `p[0..5]` into a 48-bit big-endian bitstream integer (for BE or S16LE). */
static uint64_t rd48_stream(const uint8_t *p, int is_le)
{
    return ((uint64_t)rd16_stream(p + 0, is_le) << 32) |
           ((uint64_t)rd16_stream(p + 2, is_le) << 16) |
           (uint64_t)rd16_stream(p + 4, is_le);
}

/* Verify sign-extension of a 14-bit DTS word (bits 15..14 must match bit 13). */
static int valid_14b_word(uint16_t w)
{
    uint16_t top = (uint16_t)(w >> 13);
    return top == 0U || top == 7U;
}

static struct au_info make_raw_au(int off, int len, int consume, int link, int period, int is_le)
{
    return (struct au_info){
        .off = off,
        .len = len,
        .copy_bytes = len,
        .consume = consume,
        .link = link,
        .period = period,
        .is_le = is_le
    };
}

/* Caller guarantees avail >= DTS_SYNC_LEN (4). */
static int detect_sync(const uint8_t *p, int avail)
{
    uint8_t b0 = p[0];
    if (b0 == SYNC_16BE_0) {
        if (p[1] == 0xFE && p[2] == 0x80 && p[3] == 0x01)
            return DTS_FMT_16BE;
    } else if (b0 == SYNC_16LE_0) {
        if (p[1] == 0x7F && p[2] == 0x01 && p[3] == 0x80)
            return DTS_FMT_16LE;
    } else if (b0 == SYNC_EXBE_0) {
        if (p[1] == 0x58 && p[2] == 0x20 && p[3] == 0x25)
            return DTS_FMT_EXSS_BE;
    } else if (b0 == SYNC_EXLE_0) {
        if (p[1] == 0x64 && p[2] == 0x25 && p[3] == 0x20)
            return DTS_FMT_EXSS_LE;
    } else if (b0 == SYNC_14BE_0) {
        /* 14-bit BE: word 2 top 6 bits are sign-extended 00_0001 (last 4 bits of 0x7FFE8001). */
        if (avail >= DTS_14B_SYNC_LEN && p[1] == 0xFF && p[2] == 0xE8 && p[3] == 0x00 &&
            (p[4] & 0xFCU) == 0x04U)
            return DTS_FMT_14BE;
    } else if (b0 == SYNC_14LE_0) {
        /* 14-bit LE: word 2 high byte is p[5], top 6 bits == 00_0001. */
        if (avail >= DTS_14B_SYNC_LEN && p[1] == 0x1F && p[2] == 0x00 && p[3] == 0xE8 &&
            (p[5] & 0xFCU) == 0x04U)
            return DTS_FMT_14LE;
    }
    return DTS_FMT_NONE;
}

/* Parse a DTS core header (ETSI TS 102 114 Tables 5-2 & 5-5).
 * Returns 1 if structurally valid, 0 otherwise. */
static int parse_core_header(const uint8_t *p, int avail, int fmt,
                             int *core_size, int *link, int *period)
{
    uint64_t h;
    int is_14 = 0;

    if (fmt == DTS_FMT_16BE || fmt == DTS_FMT_16LE) {
        if (avail < DTS_CORE_HDR_16B)
            return 0;
        h = rd48_stream(p + DTS_SYNC_LEN, fmt == DTS_FMT_16LE);
    } else if (fmt == DTS_FMT_14BE || fmt == DTS_FMT_14LE) {
        if (avail < DTS_CORE_HDR_14B)
            return 0;
        int is_le = (fmt == DTS_FMT_14LE);
        uint16_t r2 = rd16_stream(p + 4, is_le);
        uint16_t r3 = rd16_stream(p + 6, is_le);
        uint16_t r4 = rd16_stream(p + 8, is_le);
        uint16_t r5 = rd16_stream(p + 10, is_le);
        if (!valid_14b_word(r2) || !valid_14b_word(r3) ||
            !valid_14b_word(r4) || !valid_14b_word(r5))
            return 0;
        uint16_t w2 = r2 & 0x3FFFU;
        uint16_t w3 = r3 & 0x3FFFU;
        uint16_t w4 = r4 & 0x3FFFU;
        uint16_t w5 = r5 & 0x3FFFU;
        /* w2[9:0]=bits 32..41, w3=bits 42..55, w4=bits 56..69, w5[13:4]=bits 70..79 */
        h = ((uint64_t)(w2 & 0x3FFU) << 38) |
            ((uint64_t)w3 << 24) |
            ((uint64_t)w4 << 10) |
            ((uint64_t)w5 >> 4);
        is_14 = 1;
    } else {
        return 0;
    }

    /* Post-sync bits: FTYPE(1) SHORT(5) CPF(1) NBLKS(7) FSIZE(14) AMODE(6) SFREQ(4) RATE(5) FIXEDBIT(1) */
    int ftype = (int)((h >> 47) & 1U);
    int short_s = (int)((h >> 42) & 0x1FU);
    int nblks = (int)((h >> 34) & 0x7FU);
    int fsize = (int)((h >> 20) & 0x3FFFU);
    int sfreq = (int)((h >> 10) & 0x0FU);
    int fixedbit = (int)((h >> 4) & 1U);

    if ((ftype == 1 && short_s != DTS_CORE_NORMAL_SHORT) || nblks < DTS_CORE_MIN_NBLKS ||
        fsize < DTS_CORE_MIN_SIZE - 1 || fixedbit != 0 ||
        ((SFREQ_VALID_MASK >> sfreq) & 1U) == 0U)
        return 0;

    int raw_size = fsize + 1;
    /* 14-bit container packs 8*raw_size bits at 14 bits per 2-byte word = ceil(raw_size*4/7)*2 B. */
    *core_size = is_14 ? (int)(div7_u32((uint32_t)(raw_size * 4 + 6)) * 2U) : raw_size;

    *link = sfreq_link[sfreq] ? sfreq_link[sfreq] : DEF_LINK;
    *period = DEF_PERIOD;
    if (sfreq_link[sfreq]) {
        int per = (nblks + 1) * DTS_SAMPLES_PER_BLOCK * (int)sfreq_ratio[sfreq] * HBR_IEC_FRAME_MULT;
        if (per >= MIN_PERIOD && per <= BURST_MAX / BURST_PER_PERIOD && (per & (per - 1)) == 0)
            *period = per;
    }
    return 1;
}

/* Parse a DTS ExSS header body (caller already verified 4-byte syncword).
 * ETSI TS 102 114 Table 7-1:
 *   SYNCEXTSSH(32) UserDefinedBits(8) nExtSSIndex(2) bHeaderSizeType(1)
 *   nuExtSSHeaderSize(8 or 12) nuExSSFrameSize(16 or 20)
 * Returns exact ExSS frame byte size if header is structurally valid (even if > avail), else 0. */
static NOINLINE int parse_exss_header(const uint8_t *p, int avail, int is_le, int *ext_idx)
{
    if (avail < DTS_EXSS_HDR_BYTES)
        return 0;

    uint64_t x = rd48_stream(p + DTS_SYNC_LEN, is_le);
    int wide = (int)((x >> 37) & 1U);
    int min_hdr = wide ? DTS_EXSS_MIN_HDR_WIDE : DTS_EXSS_MIN_HDR_NARROW;
    int hdr_size = (int)(wide ? ((x >> 25) & 0xFFFU) : ((x >> 29) & 0xFFU)) + 1;
    int exss_size = (int)(wide ? ((x >> 5) & 0xFFFFFU) : ((x >> 13) & 0xFFFFU)) + 1;

    if (hdr_size < min_hdr || exss_size < hdr_size)
        return 0;
    *ext_idx = (int)((x >> 38) & 3U);
    return exss_size;
}

/* For a split syncword, hold only an exact prefix. A complete core with
 * no evidence of an extension must still play without one-frame latency. */
static int exss_prefix(const uint8_t *p, int n, int is_le)
{
    static const uint8_t sync[2][4] = {
        { SYNC_EXBE_0, 0x58, 0x20, 0x25 }, { SYNC_EXLE_0, 0x64, 0x25, 0x20 }
    };
    for (int i = 0; i < n; i++)
        if (p[i] != sync[is_le][i])
            return 0;
    return 1;
}

static int short_sync(const uint8_t *p, int n)
{
    static const uint8_t cores[4][4] = {
        { SYNC_16BE_0, 0xfe, 0x80, 0x01 }, { SYNC_16LE_0, 0x7f, 0x01, 0x80 },
        { SYNC_14BE_0, 0xff, 0xe8, 0x00 }, { SYNC_14LE_0, 0x1f, 0x00, 0xe8 }
    };
    if (n < DTS_SYNC_LEN && (exss_prefix(p, n, 0) || exss_prefix(p, n, 1)))
        return 1;
    for (int k = n < DTS_SYNC_LEN ? 0 : 2; k < 4; k++) {
        int i = 0;
        while (i < n && i < DTS_SYNC_LEN && p[i] == cores[k][i])
            i++;
        if (i == n || i == DTS_SYNC_LEN)
            return 1;
    }
    return 0;
}

/* An odd LE component can be word-aligned ([0, last]) or unpadded.
 * Never take the first byte of a following syncword to complete a word. */
static int le_word_size(const uint8_t *p, int raw_len, int avail, int is_le)
{
    if (!is_le || !(raw_len & 1) || raw_len == avail)
        return raw_len;
    int rem = avail - raw_len;
    const uint8_t *next = p + raw_len;
    /* Exactly one canonical terminal word takes precedence over a
     * one-byte sync guess, even if its last sample byte is a sync lead. */
    if (rem == 1 && p[raw_len - 1] == 0)
        return raw_len + 1;
    if ((rem < DTS_14B_SYNC_LEN && short_sync(next, rem)) ||
        (rem >= DTS_SYNC_LEN && detect_sync(next, rem) != DTS_FMT_NONE))
        return raw_len;
    return raw_len + 1;
}

/* Same-order substreams belong to the AU while their indices increase.
 * With only a sync prefix, defer until we can tell which AU owns it. */
static NOINLINE void attach_exss_chain(const uint8_t *in, int in_size, int prev_idx,
                                       struct au_info *au)
{
    while (prev_idx < DTS_EXSS_MAX_IDX && au->consume < in_size) {
        int rem = in_size - au->consume;
        const uint8_t *p = in + au->consume;
        if (!exss_prefix(p, rem < DTS_SYNC_LEN ? rem : DTS_SYNC_LEN, au->is_le))
            break;
        if (rem < DTS_EXSS_HDR_BYTES) {
            if (rem < DTS_EXSS_IDX_LEN || prev_idx < 0 ||
                    (int)((rd16_stream(p + DTS_SYNC_LEN, au->is_le) >> 6) & 3U) > prev_idx) {
                au->missing = DTS_EXSS_HDR_BYTES - rem;
                au->lookahead = 1;
            }
            break;
        }
        int idx = 0;
        int size = parse_exss_header(p, rem, au->is_le, &idx);
        if (!size || idx <= prev_idx)
            break;
        if (size > rem) {
            au->missing = size - rem;
            break;
        }
        au->len = (au->consume - au->off) + size;
        au->consume += le_word_size(p, size, rem, au->is_le);
        au->copy_bytes = au->consume - au->off;
        prev_idx = idx;
    }
}

/* Try to frame an AU starting at `in + off` (caller guarantees avail >= 4 and fmt != DTS_FMT_NONE).
 * Populates `*au` on both FRAME_COMPLETE and FRAME_TRUNCATED so scan_au never needs to re-parse. */
static NOINLINE enum frame_status try_frame_at(const uint8_t *in, int in_size, int off, int fmt,
                                               struct au_info *au)
{
    int avail = in_size - off;

    if (fmt == DTS_FMT_EXSS_BE || fmt == DTS_FMT_EXSS_LE) {
        int is_le = (fmt == DTS_FMT_EXSS_LE);
        int first_idx = 0;
        int ex_sz = 0;
        if (avail >= DTS_EXSS_HDR_BYTES) {
            ex_sz = parse_exss_header(in + off, avail, is_le, &first_idx);
            if (ex_sz <= 0)
                return FRAME_INVALID;
        } else if (off != 0) {
            return FRAME_INVALID;
        }
        if (ex_sz == 0 || ex_sz > avail) {
            *au = make_raw_au(off, avail, in_size, DEF_LINK, DEF_PERIOD, is_le);
            au->missing = (ex_sz ? ex_sz : DTS_EXSS_HDR_BYTES) - avail;
            return FRAME_TRUNCATED;
        }

        int cur = off + le_word_size(in + off, ex_sz, avail, is_le);
        *au = make_raw_au(off, ex_sz, cur, DEF_LINK, DEF_PERIOD, is_le);
        au->copy_bytes = cur - off;
        attach_exss_chain(in, in_size, first_idx, au);
        return FRAME_COMPLETE;
    }

    int is_le = (fmt == DTS_FMT_16LE || fmt == DTS_FMT_14LE);
    int is_16 = (fmt == DTS_FMT_16BE || fmt == DTS_FMT_16LE);
    int min_hdr = is_16 ? DTS_CORE_HDR_16B : DTS_CORE_HDR_14B;

    if (avail < min_hdr) {
        if (off != 0)
            return FRAME_INVALID;
        *au = make_raw_au(0, avail, in_size, DEF_LINK, DEF_PERIOD, is_le);
        au->missing = min_hdr - avail;
        return FRAME_TRUNCATED;
    }

    int core_size = 0, link = DEF_LINK, period = DEF_PERIOD;
    if (!parse_core_header(in + off, avail, fmt, &core_size, &link, &period))
        return FRAME_INVALID;

    if (core_size > avail) {
        *au = make_raw_au(off, avail, in_size, link, period, is_le);
        au->missing = core_size - avail;
        return FRAME_TRUNCATED;
    }

    int core_copy = is_16 ? le_word_size(in + off, core_size, avail, is_le) : core_size;
    int cur = off + core_copy;

    int pad_missing = 0;
    if (is_16) {
        /* Core FSIZE excludes optional padding to the next 32-bit boundary.
         * Prefer a sync immediately after the core. Only skip nonzero bytes
         * if the aligned position actually starts a same-order extension. */
        int aligned = (core_size + 3) & ~3;
        if (aligned > avail && avail > core_copy) {
            /* A partial pad alone is not a separate raw burst. Keep it
             * until the aligned position is visible. A direct sync wins. */
            if (!(is_le && (core_size & 1) && core_copy == core_size &&
                  short_sync(in + cur, avail - core_copy)))
                pad_missing = aligned - avail + 1;
        } else if (aligned > core_copy && aligned <= avail) {
            int zero_pad = 1;
            for (int i = core_copy; i < aligned; i++)
                zero_pad &= (in[off + i] == 0);
            int rem = avail - aligned;
            int direct = in_size - cur >= DTS_SYNC_LEN &&
                         detect_sync(in + cur, in_size - cur) != DTS_FMT_NONE;
            if (zero_pad || (!direct && rem > 0 &&
                    exss_prefix(in + off + aligned, rem < DTS_SYNC_LEN ? rem : DTS_SYNC_LEN, is_le)))
                cur = off + aligned;
        }
    }

    *au = (struct au_info){
        .off = off,
        .len = core_size,
        .copy_bytes = core_copy,
        .consume = cur,
        .link = link,
        .period = period,
        .core_len = core_size,
        .core_copy = core_copy,
        .has_core = 1,
        .is_le = is_le,
        .missing = pad_missing,
        .lookahead = pad_missing != 0
    };
    if (is_16)
        attach_exss_chain(in, in_size, -1, au);
    return FRAME_COMPLETE;
}

/* Cold fallback linear resync scan when `in[0..3]` does not start a complete AU.
 * If `have_trunc` is non-zero, `*au` already holds an offset-0 truncated candidate fallback. */
static NOINLINE void scan_au(const uint8_t *in, int in_size, struct au_info *au, int have_trunc)
{
    struct au_info trunc_cand = have_trunc ? *au : make_raw_au(0, in_size, in_size, DEF_LINK, DEF_PERIOD, 0);

    for (int off = 1; off <= in_size - DTS_SYNC_LEN; off++) {
        uint8_t b = in[off];
        if ((sync_lead_mask[b >> 3] & (uint8_t)(1U << (b & 7U))) == 0U)
            continue;
        int avail = in_size - off;
        int fmt = detect_sync(in + off, avail);
        if (fmt == DTS_FMT_NONE)
            continue;

        struct au_info cand;
        enum frame_status res = try_frame_at(in, in_size, off, fmt, &cand);
        if (res == FRAME_COMPLETE) {
            *au = cand;
            return;
        }
        if (res == FRAME_TRUNCATED && !have_trunc) {
            have_trunc = 1;
            trunc_cand = cand;
        }
    }

    *au = trunc_cand;
}

/* Locate and frame one DTS/DTS-HD access unit in `in[0..in_size)`.
 * Hot path: O(1) for a complete AU at offset 0. Never sets consume == 0 (conservative until
 * libamladecs.so partial-consumption loop behavior is verified on-device). */
static void parse_au(const uint8_t *in, int in_size, struct au_info *au)
{
    int have_trunc = 0;
    if (in_size < DTS_14B_SYNC_LEN && short_sync(in, in_size)) {
        *au = make_raw_au(0, in_size, in_size, DEF_LINK, DEF_PERIOD, 0);
        au->missing = DTS_14B_SYNC_LEN - in_size;
        return;
    }
    if (in_size >= DTS_SYNC_LEN) {
        int fmt = detect_sync(in, in_size);
        if (fmt != DTS_FMT_NONE) {
            enum frame_status res = try_frame_at(in, in_size, 0, fmt, au);
            if (res == FRAME_COMPLETE)
                return;
            if (res == FRAME_TRUNCATED)
                have_trunc = 1;
        }
    }
    scan_au(in, in_size, au, have_trunc);
}

/* Never block the audio thread or share writable storage with a concurrent
 * caller. An overlapping call can still pack complete frames on its own. */
static struct fragment *acquire_fragment(void)
{
    if (__atomic_exchange_n(&g_busy, 1, __ATOMIC_ACQUIRE))
        return 0;
    unsigned epoch = __atomic_load_n(&g_epoch, __ATOMIC_ACQUIRE);
    if (g_fragment.epoch != epoch) {
        g_fragment.epoch = epoch;
        g_fragment.size = g_fragment.skip = g_fragment.start = g_fragment.probe = 0;
    }
    return &g_fragment;
}

static void release_fragment(struct fragment *f)
{
    if (f)
        __atomic_store_n(&g_busy, 0, __ATOMIC_RELEASE);
}

/* A structural core header is enough to identify a seek. Do not require
 * the whole new payload, or mistake a syncword alone for a discontinuity. */
static int starts_frame(const uint8_t *in, int n, int core_only)
{
    int fmt = n >= DTS_SYNC_LEN ? detect_sync(in, n) : DTS_FMT_NONE;
    if (fmt != DTS_FMT_EXSS_BE && fmt != DTS_FMT_EXSS_LE) {
        int bytes, link, period;
        return parse_core_header(in, n, fmt, &bytes, &link, &period);
    }
    if (core_only)
        return 0;
    struct au_info next;
    return try_frame_at(in, n, 0, fmt, &next) == FRAME_COMPLETE;
}

/* A short sync at a chunk boundary can complete an old payload and
 * still turn out to be the start of a new frame. Only defer while the
 * bytes can actually form a core header. ExSS continues the current AU. */
static int partial_core(const uint8_t *p, int n)
{
    if (n <= 0 || n >= DTS_CORE_HDR_14B)
        return 0;
    if (n < DTS_14B_SYNC_LEN && p[0] != SYNC_EXBE_0 && p[0] != SYNC_EXLE_0 &&
        short_sync(p, n))
        return 1;
    int fmt = n >= DTS_SYNC_LEN ? detect_sync(p, n) : DTS_FMT_NONE;
    if (fmt == DTS_FMT_16BE || fmt == DTS_FMT_16LE)
        return n < DTS_CORE_HDR_16B;
    return fmt == DTS_FMT_14BE || fmt == DTS_FMT_14LE;
}

static void begin_core(struct fragment *f, int prefix)
{
    f->size = prefix;
    f->needed = 1;
    f->lookahead = f->skip = f->probe = 0;
}

/* Do not advance the old payload or oversized-extension drain until the
 * candidate is resolved. Only the current caller's bytes count as consumed. */
static int probe_core(struct fragment *f, const uint8_t *in, int n)
{
    int saved = f->probe;
    int fresh = starts_frame(in, n, !f->skip && f->lookahead);
    /* A new packet can have up to three leading alignment zeros. Only
     * resync early when they cannot be the remainder of the old payload. */
    if (!saved && !fresh && !f->lookahead && in[0] == 0) {
        int pad = 1;
        while (pad < 3 && pad < n && in[pad] == 0)
            pad++;
        if (pad < (f->skip ? f->skip : f->needed) && starts_frame(in + pad, n - pad, 1))
            fresh = 1;
    }
    if (saved) {
        uint8_t *hdr = f->data + f->size;
        int take = n < DTS_CORE_HDR_14B - saved ? n : DTS_CORE_HDR_14B - saved;
        for (int i = 0; i < take; i++)
            hdr[saved + i] = in[i];
        if (!fresh && starts_frame(hdr, saved + take, 1)) {
            for (int i = 0; i < saved; i++)
                f->data[i] = hdr[i];
            begin_core(f, saved);
            return 0;
        }
        if (!fresh && partial_core(hdr, saved + take)) {
            f->probe += take;
            return 1;
        }
        /* False alarm. Replay the prefix as ordinary bytes, even if the
         * original payload ended in the middle of it. */
        f->probe = 0;
        if (f->skip) {
            int drop = saved < f->skip ? saved : f->skip;
            f->skip -= drop;
            if (saved > drop) {
                for (int i = drop; i < saved; i++)
                    f->data[i - drop] = hdr[i];
                begin_core(f, saved - drop);
                return 0;
            }
        } else {
            f->size += saved;
            f->needed -= saved;
            if (f->needed <= 0) {
                f->needed = 1;
                f->lookahead = 1;
                return 0;
            }
        }
    }
    if (fresh) {
        begin_core(f, 0);
    } else if (partial_core(in, n)) {
        for (int i = 0; i < n; i++)
            f->data[f->size + i] = in[i];
        f->probe = n;
        return 1;
    }
    return 0;
}

/* Return 1 to emit, 0 to defer. Always account only for the current
 * caller's bytes. A following AU in the last chunk stays with the caller. */
static NOINLINE int frame_input(struct fragment *f, const uint8_t **input, int n, struct au_info *au)
{
    const uint8_t *in = *input;
    int held = 0, size = n;
    if (f && (f->size || f->skip || f->probe)) {
        if (f->start) {
            for (int i = 0; i < f->size; i++)
                f->data[i] = f->data[f->start + i];
            f->start = 0;
        }
        if (probe_core(f, in, n)) {
            *au = make_raw_au(0, 0, n, f->skip ? DEF_LINK : f->link, DEF_PERIOD, 0);
            return 0;
        }
        if (f->skip) {
            int skip = n < f->skip ? n : f->skip;
            f->skip -= skip;
            *au = make_raw_au(0, 0, skip, DEF_LINK, DEF_PERIOD, 0);
            return 0;
        }
        held = f->size;
        if (held) {
            /* A rejected prefix can already fill the payload buffer.
             * Keep one extra input byte for progress in that case. */
            int room = held < BURST_MAX ? BURST_MAX - held : 1;
            int take = n < room ? n : room;
            for (int i = 0; i < take; i++)
                f->data[held + i] = in[i];
            size = held + take;
            /* Tiny chunks should not rescan the entire buffered payload. */
            if (take < f->needed) {
                f->size = size;
                f->needed -= take;
                *au = make_raw_au(0, 0, take, f->link, DEF_PERIOD, 0);
                return 0;
            }
            in = f->data;
            f->size = 0;
        }
    }

    parse_au(in, size, au);
    if (!au->missing && au->consume <= held) {
        /* A short sync proved to belong to the next AU (index reset).
         * Keep the prefix plus one new byte for forward progress. Move
         * them only on the next call, after this burst has been copied. */
        if (f && f->lookahead) {
            f->start = au->consume;
            f->size = held - au->consume + 1;
            f->needed = 1;
            f->lookahead = 0;
            au->consume = 1;
            *input = in;
            return 1;
        }
        in = *input;
        size = n;
        held = 0;
        parse_au(in, size, au);
    }
    *input = in;
    if (!au->missing) {
        au->consume -= held;
        return 1;
    }

    int have = size - au->off;
    au->consume = n;
    if (!f)
        return 0;
    if (au->missing <= BURST_MAX - have) {
        /* Discard leading junk. The forward copy also handles moving a
         * resynchronized frame down inside the same buffer. */
        if (in + au->off != f->data)
            for (int i = 0; i < have; i++)
                f->data[i] = in[au->off + i];
        f->size = have;
        f->needed = au->missing;
        f->link = au->link;
        f->lookahead = au->lookahead;
        f->probe = 0;
        return 0;
    }

    /* The declared frame cannot fit. Account for any part of this call
     * beyond the carry buffer, then drain only the remaining extension.
     * Never publish the incomplete extension as its own burst. */
    int tail = au->missing - (n - (size - held));
    if (tail > 0)
        f->skip = tail;
    else
        au->consume += tail;
    if (!au->has_core)
        return 0;
    au->len = au->core_len;
    au->copy_bytes = au->core_copy;
    return 1;
}

/* Strict-aliasing-clean zeroing without calling libc memset/__aeabi_memclr.
 * Marked noinline to avoid duplicating NEON zeroing loops inside dca_decoder_process. */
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

    /* Zero only the remaining tail of the burst (never byte-swap trailing zeros). */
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
