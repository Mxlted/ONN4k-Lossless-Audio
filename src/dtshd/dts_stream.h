#ifndef DTS_STREAM_H
#define DTS_STREAM_H

#include "dts_frame.h"

/* SoftDCA has no stream handle. Keep one bounded carry between calls.
 * Lifecycle changes invalidate it even if a process call is still finishing. */
struct fragment {
    /* The extra header holds speculative bytes plus one progress byte.
     * It does not increase the maximum payload or output burst. */
    uint8_t data[BURST_MAX + DTS_MAX_PAD + DTS_CORE_HDR_14B];
    int size;
    int needed;       /* minimum new bytes before another parse is useful */
    int link;
    int skip;         /* unconsumed tail of an oversized extension */
    int start;        /* prefix of next AU retained behind a burst being emitted */
    enum wait_kind waiting;
    int probe;        /* uncommitted core prefix stored immediately after size */
    unsigned epoch;
};
static struct fragment g_fragment;
static unsigned g_epoch;
static int g_busy;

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

static void begin_core(struct fragment *f, int prefix)
{
    f->size = prefix;
    f->needed = 1;
    f->waiting = WAIT_HEADER;
    f->skip = f->probe = 0;
}

static int has_complete_au(const struct fragment *f)
{
    return f->waiting == WAIT_EXTENSION || f->waiting == WAIT_BOUNDARY;
}

/* At least one byte of the old payload must remain beyond the proposed
 * alignment. Otherwise these zeros can simply complete the old frame. */
static int alignment_room(const struct fragment *f)
{
    if (f->waiting == WAIT_HEADER || f->waiting == WAIT_EXTENSION)
        return DTS_MAX_PAD;
    int tail = f->skip ? f->skip : f->needed;
    if (f->waiting == WAIT_BOUNDARY || tail <= 1)
        return 0;
    return tail > DTS_MAX_PAD ? DTS_MAX_PAD : tail - 1;
}

/* Do not advance the old payload or oversized-extension drain until the
 * candidate is resolved. Only the current caller's bytes count as consumed. */
static int probe_core(struct fragment *f, const uint8_t *in, int n)
{
    int saved = f->probe;
    int max_pad = alignment_room(f);
    struct core_header h;
    enum frame_status status = classify_core(in, n, max_pad, &h);
    int fresh = status == FRAME_COMPLETE;
    /* A complete standalone extension can also start a new packet,
     * except while an existing AU is waiting for another extension. */
    if (!has_complete_au(f) && n >= DTS_EXSS_HDR_BYTES &&
            (in[0] == SYNC_EXBE_0 || in[0] == SYNC_EXLE_0)) {
        struct au_info next;
        fresh = try_frame_at(in, n, 0, &next) == FRAME_COMPLETE;
    }
    if (saved) {
        uint8_t *hdr = f->data + f->size;
        int room = DTS_MAX_PAD + DTS_CORE_HDR_14B - saved;
        int take = n < room ? n : room;
        for (int i = 0; i < take; i++)
            hdr[saved + i] = in[i];
        enum frame_status combined = classify_core(hdr, saved + take, max_pad, &h);
        /* A complete new header can also follow a saved prefix of pure padding. */
        if (combined == FRAME_COMPLETE && (!fresh || h.pad >= saved)) {
            for (int i = 0; i < saved; i++)
                f->data[i] = hdr[i];
            begin_core(f, saved);
            return 0;
        }
        if (!fresh && combined == FRAME_TRUNCATED) {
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
                f->waiting = WAIT_BOUNDARY;
                return 0;
            }
        }
        /* Replaying saved bytes moves the old payload boundary. A short
         * zero prefix that looked like padding may now be its final bytes. */
        if (in[0] == 0) {
            status = classify_core(in, n, alignment_room(f), &h);
            fresh = status == FRAME_COMPLETE;
        }
    }
    if (fresh) {
        begin_core(f, 0);
    } else if (status == FRAME_TRUNCATED) {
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
        if (f && has_complete_au(f)) {
            f->start = au->consume;
            f->size = held - au->consume + 1;
            f->needed = 1;
            f->waiting = WAIT_HEADER;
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
        f->waiting = au->waiting;
        f->probe = 0;
        return 0;
    }

    /* The declared frame cannot fit. Account for any part of this call
     * beyond the carry buffer, then drain only the remaining extension.
     * Never publish the incomplete extension as its own burst. */
    int tail = au->missing - (n - (size - held));
    f->waiting = WAIT_PAYLOAD;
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

#endif /* DTS_STREAM_H */
