# shellcheck shell=busybox
eq "$(printf 'Result: Parcel(00000000 00000003 pdf)' | parse_mode)" 3
eq "$(printf 'Result: Parcel(00000001 00000000 00000003 )' | parse_mode)" ""
eq "$(printf 'Result: Parcel(00000000 00000007 )' | parse_mode)" ""
eq "$(printf 'Result: Parcel(00000000 00000000)' | parse_mode)" 0
eq "$(printf 'Result: Parcel(00000000 00000003f )' | parse_mode)" ""
echo 2 > "$PROC/sys/kernel/kptr_restrict"
echo 0x0000000000000000 > "$SECTIONS/.data"
if t9015_data_base; then die "accepted masked pointer"; fi
eq "$(cat "$PROC/sys/kernel/kptr_restrict")" 2
echo 0xffffffc012345678 > "$SECTIONS/.data"
eq "$(t9015_data_base)" 0xffffffc012345678

if policy_complete "$POLICY"; then die "surround list is insufficient"; fi
make_policy || die "policy generation"
eq "$(grep -c 'dtshd raw' "$GEN_POLICY")" 1
eq "$(grep -c 'format="AUDIO_FORMAT_DTS"' "$GEN_POLICY")" 3
dts_profile='<profile name="dts raw" format="AUDIO_FORMAT_DTS" samplingRates="32000 44100 48000" channelMasks="AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1" />'
for port in "compress offload" "ms12 direct"; do
	range="/name=\"$port\"/,/<\/mixPort>/"
	grep "name=\"$port\"" "$GEN_POLICY" | grep -q 'maxOpenCount="2" maxActiveCount="1"' || die "missing second slot on $port"
	for stale in 's/ maxOpenCount="2"//' 's/maxActiveCount="1"/maxActiveCount="2"/' 's/maxOpenCount="2"/maxOpenCount="1"/'; do
		sed "$range { $stale; }" "$GEN_POLICY" > "$root/single"
		if policy_complete "$root/single"; then die "accepted wrong output limits on $port"; fi
		"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/single" > "$root/repaired"
		policy_complete "$root/repaired" || die "could not fix output limits on $port"
	done
	sed -n "$range p" "$GEN_POLICY" | grep -Fq "$dts_profile" || die "missing 7.1 DTS on $port"
	sed "$range { /name=\"dts raw\"/d; }" "$GEN_POLICY" > "$root/missing-dts"
	if policy_complete "$root/missing-dts"; then die "accepted missing DTS on $port"; fi
	"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/missing-dts" > "$root/repaired"
	cmp "$GEN_POLICY" "$root/repaired" || die "failed to repair just $port"
done
grep -q 'name="tunnel compress offload".* maxOpenCount="1">' "$GEN_POLICY" || die "tunneled output changed"
grep -q 'name="direct pcm".* maxOpenCount="3" maxActiveCount="3">' "$GEN_POLICY" || die "PCM changed"
for malformed in 'maxOpenCount="c"' 'maxOpenCount="2" maxOpenCount="1"'; do
	sed "s/maxOpenCount=\"2\"/$malformed/" "$GEN_POLICY" > "$root/bad-limit"
	if "$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/bad-limit" >/dev/null; then die "invalid port limit"; fi
done
sed 's/ maxOpenCount="2" maxActiveCount="1">/>  <!-- maxOpenCount="2" maxActiveCount="1" -->/' "$GEN_POLICY" > "$root/comments"
if policy_complete "$root/comments"; then die "comment counted as a mix port limit"; fi
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/comments" > "$root/repaired"
eq "$(grep -c 'maxOpenCount="2" maxActiveCount="1">  <!-- maxOpenCount="2" maxActiveCount="1" -->' "$root/repaired")" 2
policy_complete "$root/repaired" || die "limits beside comments"
echo "Paired passthrough slots, active limit and unchanged tunnel/PCM ports passed"
# The 7.1 mask must belong to plain DTS, even if DTS-HD supports it too.
sed '/name="dts raw"/s/ AUDIO_CHANNEL_OUT_7POINT1//' "$GEN_POLICY" > "$root/dts51"
if policy_complete "$root/dts51"; then die "accepted 5.1-only DTS"; fi
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/dts51" > "$root/repaired"
policy_complete "$root/repaired" || die "failed to supply 7.1 alongside 5.1"
# Keep existing vendor profiles, including wrapped attributes and different names.
sed 's/name="dts raw" /name="vendor" /; /name="vendor"/s/ channelMasks=/\
        channelMasks=/' "$GEN_POLICY" > "$root/wrapped"
policy_complete "$root/wrapped" || die "missed existing 7.1 DTS"
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/wrapped" > "$root/twice"
cmp "$root/wrapped" "$root/twice" || die "changed existing 7.1 DTS"
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$GEN_POLICY" > "$root/twice"
cmp "$GEN_POLICY" "$root/twice" || die "policy not idempotent"
sed '/format="AUDIO_FORMAT_DTS_HD" samplingRates/s/format="AUDIO_FORMAT_DTS_HD"/format="AUDIO_FORMAT_AC3"/' "$GEN_POLICY" > "$root/open"
"$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/open" > "$root/filled"
policy_complete "$root/filled" || die "existing HDMI port"
sed '/ms12 direct/d' "$POLICY" > "$root/bad"
if "$real_bb" awk -f "$MODDIR/common/policy.awk" "$root/bad" >/dev/null; then die "accepted missing port"; fi
echo "Parcel, codec pointer and policy checks passed"
