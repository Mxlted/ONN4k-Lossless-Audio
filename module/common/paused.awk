# Android 14 AudioFlinger. By default require one inactive, fully PAUSED
# bitstream. The listener can narrow multiple matches to the previous app.
# The Type column is blank for a normal track.
function track_row() {
    return $1 ~ /^[1-9][0-9]*$/ && $3 ~ /^[1-9][0-9]*$/ && $4 ~ /^[1-9][0-9]*$/ &&
           $5 ~ /^[1-9][0-9]*$/ && $7 ~ /^0x/
}

# VLC can leave a STARTED track after Back without ever feeding it.
# Check the disabled flag, silent gain, server position and queued frames.
function empty_track() {
    return has_ready && $2 == "no" && $7 == "0x008" && $8 ~ /^00000001$/ &&
           $14 == "-inf" && $18 ~ /^00000000$/ && $19 ~ /^[1-9][0-9]*$/ &&
           $20 ~ /^0$/ && $21 == "f"
}

NR == 1 && candidates == "handoff" && $1 == "candidate" {
    for (i = 2; i <= NF; i++) prior_empty[$i] = 1
    next
}
/may be deadlocked|DUMP (OF SERVICE )?TIMEOUT|^DUMP FAILED$/ { bad = 1 }
# The transmitter selects one of two paths. The unused I2S control can
# still say Stereo PCM throughout a Dolby Digital Plus movie on SPDIF.
/^audio source: / { source = $3; next }
/^[ \t]*[0-9]+[ \t]+ENUM[ \t]+1[ \t]+Audio (spdif format|I2S to HDMITX Format)[ \t]/ {
    if (match($0, /> [A-Za-z0-9 .()-]+,/)) {
        selected = substr($0, RSTART + 2, RLENGTH - 3)
        if ($5 == "spdif") spdif = selected
        else i2s = selected
    }
}
/^(Input|Output) thread / {
    if (mixer_rows) bad = 1
    output = ($1 == "Output")
    if (output) threads++
    format = ""
    direct = output && /\((DIRECT|OFFLOAD)\):/
    mixer = output && /\(MIXER\):/
    awake = encoded = hdmi = idle = rows = pcm = active = mixer_rows = tracks = 0
    next
}
!output { next }
/^[ \t]*Standby: no[ \t]*$/ { awake = 1 }
/^[ \t]*HAL format:/ {
    pcm = /\((AUDIO_FORMAT_)?PCM_(8_BIT|16_BIT|24_BIT_PACKED|32_BIT|8_24_BIT|FLOAT)\)/
    encoded = /\((AUDIO_FORMAT_)?(DOLBY_TRUEHD|E_AC3(_JOC)?|AC3|DTS(_HD|_HD_MA|_UHD)?|IEC61937|MAT(_[12]_[01])?)\)/
    format = $4
}
/^[ \t]*Output devices:/ {
    hdmi = /(HDMI|AUX_DIGITAL)/
    if (direct && encoded && hdmi && awake) possible = 1
    if (direct && report == "diagnose" && format ~ /^\([A-Z0-9_]+\)$/)
        printf "Direct/offload:    %s HDMI=%s awake=%s\n", format, (hdmi ? "yes" : "no"), (awake ? "yes" : "no")
}
/^[ \t]*[0-9]+ Tracks of which [0-9]+ are active/ {
    tracks = $1
    if ($5 == 0) {
        idle = (tracks == 1)
        next
    }
    # A second app may already be writing HDMI PCM. The session helper
    # independently rejects any started player owned by the source app.
    if (!(allow_pcm && mixer && pcm && hdmi)) busy = 1
    else if (candidates == "handoff") mixer_rows = $5
    if (direct && encoded && hdmi) {
        playing++
        active = ($1 == 1 && $5 == 1)
    }
}
/Type +Id +Active +Client +Session +Port Id +S +Flags +Format/ {
    rows = tracks
    has_server = /ST +Usg +CT +G db +L dB +R dB +VS dB +Server +FrmCnt/
    has_ready = has_server && /Server +FrmCnt +FrmRdy +F +Underruns/
    next
}
rows && pcm && hdmi && (mixer || direct) {
    rows--
    # A static system sound can still be draining after it has stopped.
    if (mixer_rows && $1 == "S" && $2 ~ /^[0-9]+$/ && $3 == "yes" &&
            $7 == "S" && $8 == "0x200" && $9 == "00000001") {
        mixer_rows--
        next
    }
    if (!track_row() || $6 != "A") next
    client = $3 ":" $4
    if (mixer_rows && $2 == "yes") {
        mixers = mixers (mixers ? "," : "") client
        mixer_rows--
    } else if (empty_track()) {
        key = $1 ":" client ":" $5
        if (report == "probe") empty = empty " " key
        if (key in prior_empty) mixers = mixers (mixers ? "," : "") "~" client
    }
    next
}
!direct { next }
rows {
    rows = 0
    # A second, older paused track can coexist with a late pause by the
    # departing app. An active destination should cancel the wait instead.
    if (active && $2 == "yes" && $3 ~ /^[1-9][0-9]*$/ && $6 == "A") playing_pid = $3
    if (encoded && hdmi && awake && $6 == "p") busy = 1
    # After a seek the replacement can be idle in standby while the
    # transmitter is still stuck. Never accept this for an initial request.
    if (encoded && hdmi && idle && track_row() && $2 == "no" &&
        ((awake && $6 == "P") || (report == "retry" && $6 == "I"))) {
        count++
        id = $3 " " $4 " " $5
        # A player can resume on the very same port, then pause again in
        # less than 30 seconds. Only rearm if its playback head advanced.
        if (candidates && has_server && length($18) == 8 && $18 ~ /^[0-9A-Fa-f]+$/)
            id = id " " $18
        matches[count] = id
    }
}
END {
    if (mixer_rows) bad = 1
    if (source == "SPDIF") wire = spdif
    else if (source == "I2S") wire = i2s
    else if (i2s == spdif || spdif == "") wire = i2s
    is_pcm = wire ~ /^(Stereo PCM|Multi-channel LPCM|HIGH SR Stereo LPCM)$/
    if (report == "probe") {
        if (!bad && possible && !is_pcm) print "candidate" empty
    } else if (report == "diagnose") {
        printf "AudioFlinger:      %s, active output=%s, paused HDMI matches=%d\n", \
            (bad || !threads ? "unavailable" : "readable"), (busy ? "yes" : "no"), count
        if (!bad && wire != "") print "HDMI transmitter:  " wire
    } else if (report == "result") {
        if (bad || !threads || wire == "") print "unconfirmed"
        else if (playing) print "active_bitstream"
        else if (is_pcm) print "released"
        else print "encoded"
    } else if (bad || !threads) {
        if (report != "single") print "unavailable"
    } else if (candidates && playing == 1 && playing_pid) print "playing " playing_pid
    else if (report != "single" && is_pcm) print "pcm"
    else if (report == "retry" &&
             wire !~ /^(Dolby TrueHD|Dolby Digital|Dolby Digital Plus|DTS|DTS-HD|DTS-HD MA|DTS RAW Mode)$/)
        print "unavailable"
    else if (count && (count == 1 || candidates) && !busy) {
        suffix = candidates == "handoff" ? "|" mixers : ""
        for (i = 1; i <= count; i++) print matches[i] suffix
    } else if (report != "single") {
        if (busy) print "busy"
        else if (count > 1) print "multiple"
        else print "missing"
    }
}
