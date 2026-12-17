# Android 14 AudioFlinger. Emit client PID, session and port only for one
# inactive, fully PAUSED bitstream still keeping its HDMI output awake.
# The "Type" column is blank for a normal track. Reject unfamiliar layouts.
(/may be deadlocked/ || /DUMP TIMEOUT/ || /DUMP OF SERVICE TIMEOUT/) { bad = 1 }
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
    output = ($1 == "Output")
    if (output) threads++
    format = ""
    direct = output && /\((DIRECT|OFFLOAD)\):/
    mixer = output && /\(MIXER\):/
    awake = encoded = hdmi = idle = rows = pcm = 0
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
    if (direct && report == 1 && format ~ /^\([A-Z0-9_]+\)$/)
        printf "Direct/offload:    %s HDMI=%s awake=%s\n", format, (hdmi ? "yes" : "no"), (awake ? "yes" : "no")
}
/^[ \t]*[0-9]+ Tracks of which [1-9][0-9]* are active/ {
    # A second app may already be writing HDMI PCM. The session helper
    # independently rejects any started player owned by the source app.
    if (!(allow_pcm && mixer && pcm && hdmi)) busy = 1
}
!direct { next }
/^[ \t]*1 Tracks of which 0 are active/ { idle = 1 }
/Type +Id +Active +Client +Session +Port Id +S +Flags +Format/ { rows = 1; next }
rows {
    rows = 0
    # After a seek the replacement can be idle in standby while the
    # transmitter is still stuck. Never accept this for an initial request.
    if (encoded && hdmi && idle &&
        $1 ~ /^[0-9]+$/ && $2 == "no" && $3 ~ /^[1-9][0-9]*$/ &&
        $4 ~ /^[1-9][0-9]*$/ && $5 ~ /^[1-9][0-9]*$/ && $7 ~ /^0x/ &&
        ((awake && $6 == "P") || (report == 4 && $6 == "I"))) {
        count++
        id = $3 " " $4 " " $5
    }
}
END {
    if (source == "SPDIF") wire = spdif
    else if (source == "I2S") wire = i2s
    else if (i2s == spdif || spdif == "") wire = i2s
    is_pcm = wire ~ /^(Stereo PCM|Multi-channel LPCM|HIGH SR Stereo LPCM)$/
    if (report == 5) {
        if (!bad && possible && !is_pcm) print "candidate"
    } else if (report == 1) {
        printf "AudioFlinger:      %s, active output=%s, paused HDMI matches=%d\n", \
            (bad || !threads ? "unavailable" : "readable"), (busy ? "yes" : "no"), count
        if (!bad && wire != "") print "HDMI transmitter:  " wire
    } else if (report == 4) {
        if (bad || !threads || wire == "") exit
        if (is_pcm) print "PCM"
        else if (count == 1 && !busy &&
                 wire ~ /^(Dolby TrueHD|Dolby Digital|Dolby Digital Plus|DTS|DTS-HD|DTS-HD MA|DTS RAW Mode)$/)
            print id
    } else if (report == 3) {
        if (bad || !threads || wire == "") print "PCM requested, release unconfirmed"
        else if (is_pcm) print "Silent track, HDMI reports PCM"
        else print "Silent track, HDMI still reports a bitstream"
    } else if (report == 2 && !bad && is_pcm) print "HDMI already reports PCM"
    else if (count == 1 && !busy && !bad) print id
    else if (report == 2) {
        if (bad || !threads) print "AudioFlinger unavailable"
        else if (busy) print "Skipped (active output)"
        else if (count > 1) print "Skipped (multiple paused HDMI tracks)"
        else print "No paused HDMI track"
    }
}
