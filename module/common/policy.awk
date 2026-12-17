# Edit only the known non-tunneled output ports and surround format list.
# Run again with -v verify=1 to check the result without repairing it.
BEGIN {
    dts = "AUDIO_FORMAT_DTS"
    hd = "AUDIO_FORMAT_DTS_HD"
    thd = "AUDIO_FORMAT_DOLBY_TRUEHD"
    channels = "AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1"
}

function add(fmt,    rate, name) {
    if (seen[section,fmt]) return
    if (verify) { failed = 1; return }
    if (section == "formats") {
        print indent "    <format name=\"" fmt "\" />"
    } else {
        rate = fmt == dts ? "32000 44100 48000" : "44100 48000 88200 96000 192000"
        name = fmt == dts ? "dts raw" : "dtshd raw"
        if (section == "hdmi") name = ""
        print indent "    <profile name=\"" name "\" format=\"" fmt \
              "\" samplingRates=\"" rate "\" channelMasks=\"" channels "\" />"
    }
}

# A paused offload client can reopen its output when Android evicts it,
# evicting the new player's track in turn. Keep a second slot available
# for the handoff, but allow only one active stream on this port.
function port_limit(tag, attr, value,    token, pattern, rest) {
    token = attr "=\"" value "\""
    pattern = "[ \t]" attr "[ \t]*=[ \t]*\"[0-9]+\""
    if (index(tag, attr)) {
        if (!match(tag, pattern)) exit 1
        rest = substr(tag, RSTART + RLENGTH)
        if (index(rest, attr)) exit 1
        if (verify && substr(tag, RSTART + 1, RLENGTH - 1) != token) failed = 1
        if (!verify) sub(pattern, " " token, tag)
    } else if (verify || !sub(/>/, " " token ">", tag)) failed = 1
    return tag
}

# Media3 checks MKV A_DTS against plain DTS on each mix port. Read one
# profile at a time so a wrapped tag works and a DTS-HD mask cannot count.
function read_profiles(text,    end, tag) {
    pending = pending " " text
    while ((end = index(pending, ">"))) {
        tag = substr(pending, 1, end)
        pending = substr(pending, end + 1)
        if (tag !~ /<profile[ \t]/) continue
        if (tag ~ /[ \t]format="AUDIO_FORMAT_DTS_HD"/) seen[section,hd] = 1
        if (tag !~ /[ \t]format="AUDIO_FORMAT_DTS"/) continue
        if (section == "hdmi" || tag ~ /[ \t]channelMasks="([^"]*[ \t])?AUDIO_CHANNEL_OUT_7POINT1([ \t]|")/)
            seen[section,dts] = 1
    }
}

function finish() {
    if (section == "formats") add(thd)
    if (section == "hdmi") add(dts)
    add(hd)
    if (section == "compress" || section == "direct") add(dts)
    done[section]++
    pending = ""
    section = ""
}

{
    # Amlogic may wrap flags and role attributes on a second line.
    if (!comment && $0 ~ /^[ \t]*<(devicePort|mixPort)([ \t]|$)/) {
        while ($0 !~ />/) {
            if ((getline more) <= 0 || more ~ /^[^>]*</) exit 1
            sub(/^[ \t]*/, "", more)
            $0 = $0 " " more
        }
    }
    # Ignore commented-out profiles; keep comments as supplied.
    line = $0
    if (comment) {
        if (!sub(/^.*-->/, "", line)) line = ""
        else comment = 0
    }
    while ((start = index(line, "<!--"))) {
        tail = substr(line, start + 4)
        line = substr(line, 1, start - 1)
        stop = index(tail, "-->")
        if (!stop) { comment = 1; break }
        line = line substr(tail, stop + 3)
    }
    if (line ~ /<surroundSound[ >]/) surround = 1
    if (line ~ /<\/surroundSound>/) surround = 0
    if (line ~ /<\/audioPolicyConfiguration>/) root_end = 1

    if (section == "") {
        if (line ~ /<mixPort[ \t]/ && line ~ /name="compress offload"/) section = "compress"
        else if (line ~ /<mixPort[ \t]/ && line ~ /name="ms12 direct"/) section = "direct"
        else if (line ~ /<devicePort[ \t]/ && line ~ /tagName="HDMI Out"/ && line ~ /role="sink"/) section = "hdmi"
        else if (surround && line ~ /<formats>/) section = "formats"
        if (section != "") {
            match($0, /^[ \t]*/)
            indent = substr($0, 1, RLENGTH)
            if (done[section] || line ~ /HW_AV_SYNC/ || line ~ />.*</ || line !~ />/) exit 1
            if (section == "compress" || section == "direct") {
                if (line !~ /^[ \t]*<mixPort[ \t]/ || line ~ /\/>/ || line !~ />[ \t\r]*$/) exit 1
                # Edit the opening tag only. Leave trailing comments untouched.
                boundary = index($0, ">")
                tag = substr($0, 1, boundary)
                if (tag !~ /^[ \t]*<mixPort([ \t]+[A-Za-z_:][-A-Za-z_:.0-9]*[ \t]*=[ \t]*("[^"<>]*"|'[^'"<>]*'))+[ \t]*>$/) exit 1
                tag = port_limit(tag, "maxOpenCount", 2)
                tag = port_limit(tag, "maxActiveCount", 1)
                $0 = tag substr($0, boundary + 1)
            }
            if (line ~ /\/>/) {
                if (verify || section != "hdmi" || !sub(/\/>[ \t]*$/, ">")) exit 1
                print
                finish()
                print indent "</devicePort>"
                next
            }
        }
    } else {
        if (line ~ /<(mixPort|devicePort|formats)[ \t>]/) exit 1
        if (section == "formats") {
            if (line ~ /name="AUDIO_FORMAT_DOLBY_TRUEHD"/) seen[section,thd] = 1
            if (line ~ /name="AUDIO_FORMAT_DTS_HD"/) seen[section,hd] = 1
            if (line ~ /<\/formats>/) finish()
        } else {
            read_profiles(line)
            if ((section == "hdmi" && line ~ /<\/devicePort>/) ||
                (section != "hdmi" && line ~ /<\/mixPort>/)) finish()
        }
    }
    if (!verify) print
}
END {
    if (failed || comment || section || surround || !root_end ||
        !done["compress"] || !done["direct"] || !done["hdmi"] || !done["formats"]) exit 1
}
