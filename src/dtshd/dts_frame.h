#ifndef DTS_FRAME_H
#define DTS_FRAME_H

/* Stateless framing and timing. No access to decoder carry or audio outputs. */
#include <stdint.h>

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
#define DTS_MAX_PAD            3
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

/* Only a declared payload length limits how many alignment bytes can
 * precede a new core. A short header gives no such boundary. */
enum wait_kind {
    WAIT_PAYLOAD,
    WAIT_HEADER,
    WAIT_EXTENSION,  /* complete AU followed by a possible ExSS header */
    WAIT_BOUNDARY    /* complete AU with unresolved trailing bytes */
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
    enum wait_kind waiting;
};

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
        return (uint16_t)((p[0] << 8) | p[1]);
    return (uint16_t)((p[1] << 8) | p[0]);
}

/* Read 6 bytes at `p[0..5]` into a 48-bit big-endian bitstream integer (for BE or S16LE). */
static uint64_t rd48_stream(const uint8_t *p, int is_le)
{
    return ((uint64_t)rd16_stream(p, is_le) << 32) |
           ((uint64_t)rd16_stream(p + 2, is_le) << 16) |
           rd16_stream(p + 4, is_le);
}

/* Verify sign-extension of a 14-bit DTS word (bits 15..14 must match bit 13). */
static int valid_14b_word(uint16_t w)
{
    unsigned top = w >> 13;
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
        uint16_t w2 = r2 & 0x3FFU;
        uint16_t w3 = r3 & 0x3FFFU;
        uint16_t w4 = r4 & 0x3FFFU;
        uint16_t w5 = r5 & 0x3FFFU;
        /* w2[9:0]=bits 32..41, w3=bits 42..55, w4=bits 56..69, w5[13:4]=bits 70..79 */
        h = ((uint64_t)w2 << 38) |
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

struct core_header {
    int pad;
    int fmt;
    int missing;
    int size;
    int link;
    int period;
};

/* Classify the same prefix at packet start and while probing a seek. A
 * partial match includes alignment alone, but never arbitrary leading junk.
 * Do not retain alignment beyond a known payload boundary. */
static enum frame_status classify_core(const uint8_t *p, int n, int max_pad, struct core_header *h)
{
    int pad = 0;
    while (pad < n && pad < max_pad && p[pad] == 0)
        pad++;
    h->pad = pad;
    p += pad;
    n -= pad;
    if (!n) {
        h->missing = 1;
        return FRAME_TRUNCATED;
    }
    if (p[0] == SYNC_EXBE_0 || p[0] == SYNC_EXLE_0)
        return FRAME_INVALID;
    int fmt = n >= DTS_SYNC_LEN ? detect_sync(p, n) : DTS_FMT_NONE;
    if (fmt == DTS_FMT_NONE) {
        if (n >= DTS_14B_SYNC_LEN || !short_sync(p, n))
            return FRAME_INVALID;
        h->missing = DTS_14B_SYNC_LEN - n;
        return FRAME_TRUNCATED;
    }
    int bytes = (fmt == DTS_FMT_16BE || fmt == DTS_FMT_16LE) ? DTS_CORE_HDR_16B : DTS_CORE_HDR_14B;
    if (n < bytes) {
        h->missing = bytes - n;
        return FRAME_TRUNCATED;
    }
    h->fmt = fmt;
    if (!parse_core_header(p, n, fmt, &h->size, &h->link, &h->period))
        return FRAME_INVALID;
    return FRAME_COMPLETE;
}

/* An odd LE component can be word-aligned ([0, last]) or unpadded. */
static int le_word_size(const uint8_t *p, int raw_len, int avail, int is_le)
{
    if (!is_le || !(raw_len & 1) || raw_len == avail)
        return raw_len;
    int rem = avail - raw_len;
    const uint8_t *next = p + raw_len;
    /* A final [0, byte] is ambiguous when byte could start a syncword.
     * Prefer the padded word when no further bytes are available. */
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
                au->waiting = WAIT_EXTENSION;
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

/* Only the start of a packet may carry a speculative short header.
 * During a scan past unrelated bytes require the entire header. */
static NOINLINE enum frame_status try_frame_at(const uint8_t *in, int in_size, int off,
                                               struct au_info *au)
{
    int avail = in_size - off;
    int fmt = DTS_FMT_NONE;
    if (in[off] == SYNC_EXBE_0 || in[off] == SYNC_EXLE_0) {
        if (avail >= DTS_SYNC_LEN)
            fmt = detect_sync(in + off, avail);
        else if (off == 0 && exss_prefix(in, avail, in[0] == SYNC_EXLE_0)) {
            *au = make_raw_au(0, avail, in_size, DEF_LINK, DEF_PERIOD, 0);
            au->missing = DTS_EXSS_HDR_BYTES - avail;
            au->waiting = WAIT_HEADER;
            return FRAME_TRUNCATED;
        }
    }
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
            au->waiting = ex_sz ? WAIT_PAYLOAD : WAIT_HEADER;
            return FRAME_TRUNCATED;
        }

        int cur = off + le_word_size(in + off, ex_sz, avail, is_le);
        *au = make_raw_au(off, ex_sz, cur, DEF_LINK, DEF_PERIOD, is_le);
        au->copy_bytes = cur - off;
        attach_exss_chain(in, in_size, first_idx, au);
        return FRAME_COMPLETE;
    }

    struct core_header h;
    enum frame_status status = classify_core(in + off, avail, off ? 0 : DTS_MAX_PAD, &h);
    if (status == FRAME_INVALID)
        return FRAME_INVALID;
    if (status == FRAME_TRUNCATED) {
        if (off)
            return FRAME_INVALID;
        /* Retain an all-zero prefix until the next byte distinguishes
         * alignment from payload. Once sync starts, drop only the pad. */
        int start = h.pad == avail ? 0 : h.pad;
        *au = make_raw_au(start, avail - start, in_size, DEF_LINK, DEF_PERIOD, 0);
        au->missing = h.missing;
        au->waiting = WAIT_HEADER;
        return FRAME_TRUNCATED;
    }

    off += h.pad;
    avail -= h.pad;
    int is_le = (h.fmt == DTS_FMT_16LE || h.fmt == DTS_FMT_14LE);
    int is_16 = (h.fmt == DTS_FMT_16BE || h.fmt == DTS_FMT_16LE);
    int core_size = h.size, link = h.link, period = h.period;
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
        .waiting = pad_missing ? WAIT_BOUNDARY : WAIT_PAYLOAD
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
        struct au_info cand;
        enum frame_status res = try_frame_at(in, in_size, off, &cand);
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

/* Prefer a complete frame at offset zero. Keep a truncated candidate
 * only if the rest of the buffer has no complete frame. */
static void parse_au(const uint8_t *in, int in_size, struct au_info *au)
{
    enum frame_status status = try_frame_at(in, in_size, 0, au);
    if (status != FRAME_COMPLETE)
        scan_au(in, in_size, au, status == FRAME_TRUNCATED);
}

#endif /* DTS_FRAME_H */
