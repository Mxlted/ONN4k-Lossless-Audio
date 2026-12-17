# shellcheck shell=busybox
# VLC can leave a started stereo AudioTrack after Back. The mixer reports
# it inactive, disabled and empty even while a navigation sound plays.
(
	cat > "$root/empty" <<'EOF'
Output thread 0xb, type 0 (MIXER):
  Standby: yes
  HAL format: 0x1 (AUDIO_FORMAT_PCM_16_BIT)
  Output devices: 0x400 (AUDIO_DEVICE_OUT_HDMI)
  1 Tracks of which 0 are active
    Type     Id Active Client Session Port Id S  Flags   Format Chn mask  SRate ST Usg CT  G db  L dB  R dB  VS dB   Server FrmCnt  FrmRdy F Underruns  Flushed BitPerfect   Latency
             59     no    142     337     143 A  0x008 00000001 00000003  48000  3   1  2  -inf     0     0     0  00000000   3848       0 f         0        0      false   86.00 k
EOF
	cat "$root/empty" "$root/offload" > "$root/audio"
	eq "$(paused_output initial 1 handoff)" "42 73 101|"
	check_home "$app" tv.launcher
	eq "$(cat "$root/last_mixers")" "~142:337"
	! grep -Eq '142:337|59:142' "$LOG" "$STATE/home.result" "$STATE/home.attempt" || die "leaked inactive track"
	rm "$STATE/home.attempt"
	: > "$root/requests"
	switch_probe=$(paused_output probe)
	for change in 's/143 A/144 A/' 's/59 /60 /' 's/337 /338 /' 's/142 /144 /' \
		's/0x008/0x000/' 's/00000000 /0000000F /' 's/0 f /1 f /' 's/-inf/0/' \
		's/FrmRdy/unknown/' 's/ A / P /' 's/PCM_16_BIT/E_AC3/' 's/HDMI/BLUETOOTH_A2DP/' \
		's/00000001 /0C000000 /' 's/ no / yes /' 's/143 A/0 A/'; do
		sed "$change" "$root/empty" > "$root/audio"
		cat "$root/offload" >> "$root/audio"
		eq "$(paused_output initial 1 handoff)" "42 73 101|"
	done
	sed -e 's/1 Tracks of which 0/2 Tracks of which 1/' -e 's/Standby: yes/Standby: no/' "$root/empty" > "$root/audio"
	echo '       S     56    yes    724     113      32 S  0x200 00000001 00000003  48000  1   d  4  -10  0  0  0  00025740   4512   0 A  0  0 false' >> "$root/audio"
	cat "$root/offload" >> "$root/audio"
	eq "$(paused_output initial 1 handoff)" "42 73 101|~142:337"
	sed -e 's/(MIXER)/(DIRECT)/' -e 's/00000003 /0000003F /' "$root/empty" > "$root/audio"
	cat "$root/offload" >> "$root/audio"
	switch_probe=$(paused_output probe)
	eq "$(paused_output retry 1 handoff)" "42 73 101|~142:337"
	cp "$root/sample" "$root/audio"
)
echo "Empty PCM tracks require matching port, flags and zero frames before and after the pause"

# Device reproduction: a paused OFFLOAD track in Stremio still holds the
# transmitter in Dolby TrueHD while another app is actively mixing PCM.
(
	cp "$root/audio" "$root/quiet"
	printf 'com.stremio.one\000' > "$PROC/42/cmdline"
	printf '[0,com.stremio.one/.Video,resume]\n[0,tv.launcher/.Home,resume]\n[0,other.app/.Play,resume]\n' > "$root/handoff"
	echo 'topResumedActivity=ActivityRecord{123 u0 other.app/.Play t42}' > "$root/tasks"
	cat "$root/mixer" "$root/offload" > "$root/audio"
	eq "$(paused_output initial)" busy
	eq "$(paused_output initial 1)" "42 73 101"
	eq "$(paused_output initial 1 handoff)" "42 73 101|142:337"
	sed 's/142     337/144     341/' "$root/mixer" >> "$root/audio"
	eq "$(paused_output initial 1 handoff)" "42 73 101|142:337,144:341"
	for change in 's/Port Id/unknown/' 's/ yes / no /' 's/142 /0 /' 's/337 /0 /' 's/1 are active/2 are active/'; do
		sed "$change" "$root/mixer" > "$root/audio"
		cat "$root/offload" >> "$root/audio"
		eq "$(paused_output initial 1 handoff)" unavailable
	done
	paused_output diagnose | grep -q 'HDMI transmitter:  Dolby TrueHD' || die "wrong selected format"
	for change in 's/(MIXER)/(DIRECT)/' 's/PCM_16_BIT/E_AC3/' 's/OUT_HDMI/OUT_BLUETOOTH_A2DP/'; do
		sed "$change" "$root/mixer" > "$root/audio"
		cat "$root/offload" >> "$root/audio"
		read_activities < "$root/handoff"
		[ ! -s "$root/requests" ] || die "other output allowed"
	done
	cat "$root/mixer" "$root/offload" > "$root/audio"
	cp "$root/tasks" "$root/next-app"
	for unsafe in 'u0 com.stremio.one/.Video' 'u10 other.app/.Play' 'u0 other.app/.Play mode=pinned'; do
		echo "topResumedActivity=ActivityRecord{ab12 $unsafe t42}" > "$root/tasks"
		read_activities < "$root/handoff"
	done
	mv "$root/next-app" "$root/tasks"
	# A different source package must still match the HDMI track owner.
	check_home other.app tv.launcher
	[ ! -s "$root/requests" ] || die "unsafe handoff"
	read_activities < "$root/handoff"
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one"
	eq "$(cat "$root/last_mixers")" "142:337"
	# The warm helper gets only a confirmed pair. Test both the early
	# path and a slow pause without shortening the fallback waits.
	for timing in early late never returned unloaded pcm; do
		rm -f "$STATE/home.attempt" "$root/vm_start"
		: > "$root/requests"
		: > "$root/waits"
		echo 'topResumedActivity=ActivityRecord{123 u0 other.app/.Play t42}' > "$root/tasks"
		cat "$root/mixer" "$root/offload" > "$root/audio"
		if [ "$timing" = late ] || [ "$timing" = never ]; then
			sed -i 's/ P / A /' "$root/audio"
		fi
		(
			# shellcheck disable=SC2329 # used in check_home_candidate
			sleep() {
				echo "$1" >> "$root/waits"
				case "$timing:$(wc -l < "$root/waits")" in
				late:5) sed -i 's/ A  0x000 0E/ P  0x000 0E/' "$root/audio" ;;
				returned:2) echo 'topResumedActivity=ActivityRecord{ab12 u0 com.stremio.one/.Video t2}' > "$root/tasks" ;;
				unloaded:2) : > "$PROC/modules" ;;
				pcm:2) echo 0 > "$root/mode" ;;
				esac
			}
			check_home com.stremio.one tv.launcher
		)
		case "$timing" in
		early|late)
			eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one"
			if [ "$timing" = early ]; then
				eq "$(cat "$root/vm_start")" 2
				eq "$(paste -sd, "$root/waits")" "0.75,0.25,1"
			else
				eq "$(cat "$root/vm_start")" 6
				eq "$(paste -sd, "$root/waits")" "0.75,0.25,0.5,1,2,0.25,1"
			fi ;;
		*) [ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "early request on $timing" ;;
		esac
		echo 3 > "$root/mode"
		echo 't9015rate 1' > "$PROC/modules"
	done
	echo 'topResumedActivity=ActivityRecord{123 u0 other.app/.Play t42}' > "$root/tasks"
	sed -e 's/ P / S /' -e 's/Standby: no/Standby: yes/' "$root/offload" > "$root/audio"
	eq "$(paused_output result)" encoded
	sed -i 's/Stereo PCM, DTS, > Dolby TrueHD/> Stereo PCM, DTS, Dolby TrueHD/' "$root/audio"
	eq "$(paused_output result)" released
	echo 'DUMP TIMEOUT' >> "$root/audio"
	eq "$(paused_output result)" unconfirmed
	# Stremio can immediately allocate a new port with the same session.
	# Standby does not identify the format actually reaching HDMI.
	sed -e 's/101 P /102 I /' -e 's/Standby: no/Standby: yes/' "$root/offload" > "$root/idle"
	cp "$root/idle" "$root/audio"
	eq "$(paused_output initial 1)" missing
	eq "$(paused_output retry 1)" "42 73 102"
	for variant in pcm stuck resumed newclient newsession unknown unavailable; do
		rm -f "$STATE/home.attempt"
		: > "$root/requests"
		cat "$root/mixer" "$root/offload" > "$root/audio"
		case "$variant" in
		pcm) sed 's/Stereo PCM, DTS, > Dolby TrueHD/> Stereo PCM, DTS, Dolby TrueHD/' "$root/idle" ;;
		stuck) cat "$root/idle" ;;
		resumed) sed 's/ I / A /' "$root/idle" ;;
		newclient) sed 's/42 /43 /' "$root/idle" ;;
		newsession) sed 's/73 /74 /' "$root/idle" ;;
		unknown) sed '/HDMITX Format/d' "$root/idle" ;;
		unavailable) cat "$root/idle"; echo 'DUMP TIMEOUT' ;;
		esac > "$root/after_seek"
		cat "$root/mixer" >> "$root/after_seek"
		read_activities < "$root/handoff"
		if [ "$variant" = stuck ]; then
			eq "$(wc -l < "$root/requests")" 2
			eq "$(tail -1 "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one 91234"
			grep -q 'Seek fallback' "$STATE/home.result" || die "no fallback diagnosis"
		else
			eq "$(wc -l < "$root/requests")" 1
			if [ "$variant" = pcm ]; then eq "$(cat "$STATE/home.result")" "Seek requested, HDMI reports PCM"; fi
		fi
		! grep -q '91234' "$LOG" "$STATE/home.result" || die "leaked pause timestamp"
	done
	rm "$root/after_seek"
	# Listener restart during a movie, then logcat's header and first Home.
	rm "$STATE/home.attempt"
	: > "$root/requests"
	cp "$root/offload" "$root/audio"
	echo 'topResumedActivity=ActivityRecord{ab12 u0 com.stremio.one/.Video t2}' > "$root/tasks"
	# shellcheck disable=SC2329 # simulate the Home event arriving after the first foreground lookup
	sleep() { cp "$root/home-task" "$root/tasks"; }
	printf '%s\n' '--------- beginning of events' '[0,tv.launcher/.Home,resume]' | read_activities
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.stremio.one"
	mv "$root/quiet" "$root/audio"
	rm "$STATE/home.attempt"
	: > "$root/requests"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
)
echo "Stremio to Home to active PCM, launcher restart and physical HDMI readback passed"

# Plex unregisters its controller on Home. The active SPDIF path carries
# E-AC3 JOC even while the unused I2S selector already says Stereo PCM.
(
	HDMI_CONFIG=$root/hdmi_config
	printf 'audio source: SPDIF\n' > "$HDMI_CONFIG"
	cp "$root/audio" "$root/pre-plex"
	cp "$root/tasks" "$root/pre-plex-tasks"
	cat "$root/mixer" "$root/plex" > "$root/audio"
	paused_output diagnose | grep -q 'HDMI transmitter:  Dolby Digital Plus' || die "SPDIF Dolby hidden"
	eq "$(paused_output retry 1)" "42 73 101"
	echo 'audio source: I2S' > "$HDMI_CONFIG"
	eq "$(paused_output retry 1)" pcm
	eq "$(paused_output probe)" ""
	echo 'audio source: unknown' > "$HDMI_CONFIG"
	eq "$(paused_output retry 1)" unavailable
	echo 'audio source: I2S' > "$HDMI_CONFIG"
	sed 's/> Stereo PCM, DTS, Dolby Digital Plus, Dolby TrueHD/Stereo PCM, DTS, Dolby Digital Plus, > Dolby TrueHD/' "$root/plex" > "$root/audio"
	paused_output diagnose | grep -q 'HDMI transmitter:  Dolby TrueHD' || die "wrong I2S selector"
	eq "$(paused_output probe)" candidate
	cat "$root/mixer" "$root/plex" > "$root/audio"
	echo 'audio source: SPDIF' > "$HDMI_CONFIG"
	sed 's/Stereo PCM, DTS, > Dolby Digital Plus/> Stereo PCM, DTS, Dolby Digital Plus/' "$root/audio" > "$root/after_pcm"
	for name in com.plexapp.android com.stremio.one any.new.player; do
		for route in direct home; do
			: > "$root/requests"
			rm -f "$STATE/home.attempt"
			cat "$root/mixer" "$root/plex" > "$root/audio"
			printf '%s:service\000' "$name" > "$PROC/42/cmdline"
			echo 'topResumedActivity=ActivityRecord{ab12 u0 next.video/.Playback t21}' > "$root/tasks"
			{
				printf '[0,%s/.Video,resume]\n' "$name"
				if [ "$route" = home ]; then echo '[0,tv.launcher/.Home,resume]'; fi
				echo '[0,next.video/.Playback,resume]'
			} > "$root/switched"
			read_activities < "$root/switched"
			eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $name"
			eq "$(cat "$STATE/home.result")" "Silent track, HDMI reports PCM"
			eq "$(paused_output initial 1)" pcm
			rm -f "$STATE/home.attempt"
			read_activities < "$root/switched"
			eq "$(wc -l < "$root/requests")" 1
		done
	done
	! grep -Eq 'com.plexapp|any.new|next.video|142:337' "$LOG" "$STATE/home.result" || die "leaked player"
	mv "$root/pre-plex" "$root/audio"
	mv "$root/pre-plex-tasks" "$root/tasks"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
	rm -f "$root/after_pcm"
	: > "$root/requests"
)
echo "App-independent Home and direct switches, active SPDIF and concurrent PCM passed"

# The second player can keep its own paused output open. Exercise both
# directions, including a new port after a seek and a same-port resume.
(
	printf 'com.plexapp.android\000' > "$PROC/42/cmdline"
	printf 'com.stremio.one:video\000' > "$PROC/50/cmdline"
	sed -e 's/42 /50 /' -e 's/73 /81 /' -e 's/101 /109 /' "$root/offload" > "$root/truehd"
	sed '/ENUM/d' "$root/plex" > "$root/ddp"
	rm -f "$STATE/home.attempt"
	: > "$root/requests"
	echo 'topResumedActivity=ActivityRecord{ab12 u0 com.stremio.one/.Player t2}' > "$root/tasks"
	cat "$root/ddp" "$root/truehd" > "$root/audio"
	check_home com.plexapp.android tv.launcher
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 com.plexapp.android"
	echo 'topResumedActivity=ActivityRecord{ab12 u0 com.plexapp.android/.Player t1}' > "$root/tasks"
	sed 's/109 P /110 I /' "$root/audio" > "$root/after_seek"
	check_home com.stremio.one tv.launcher
	eq "$(wc -l < "$root/requests")" 3
	eq "$(tail -n 1 "$root/requests")" "/system/bin PausedTrack 50 81 com.stremio.one 91234"
	rm "$root/after_seek" "$STATE/home.attempt"
	: > "$root/requests"
	for change in active unknown same; do
		cat "$root/truehd" > "$root/audio"
		case "$change" in
		active) sed -e 's/0 are active/1 are active/' -e 's/ no / yes /' -e 's/ P / A /' "$root/ddp" ;;
		unknown) sed 's/42 /99 /' "$root/ddp" ;;
		same) sed 's/42 /50 /' "$root/ddp" ;;
		esac >> "$root/audio"
		check_home com.stremio.one tv.launcher
		[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "unsafe second owner: $change"
		if [ "$change" = active ]; then
			eq "$(cat "$STATE/home.result")" "Skipped (active HDMI bitstream)"
			eq "$(paused_for_client retry com.stremio.one)" destination
			cp "$root/audio" "$root/plex-started"
		fi
	done
	# A new player on the leading read appears in the dump. A player
	# starting on the trailing read is vetoed by the helper instead.
	for read_at in 2 3 4 5; do
		: > "$root/reads"
		cp "$root/truehd" "$root/audio"
		cp "$root/plex-started" "$root/late_output"
		echo "$read_at" > "$root/late_at"
		if [ "$read_at" -ge 4 ]; then cp "$root/truehd" "$root/after_seek"; fi
		check_home com.stremio.one tv.launcher
		eq "$(wc -l < "$root/reads")" "$read_at"
		if [ "$read_at" -lt 4 ]; then
			[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "late destination interrupted"
		else
			eq "$(cat "$root/requests")" "/system/bin PausedTrack 50 81 com.stremio.one"
			rm "$root/after_seek" "$STATE/home.attempt"
		fi
		case "$read_at" in
		2|4) eq "$(cat "$STATE/home.result")" "Skipped (active HDMI bitstream)" ;;
		3|5) eq "$(cat "$STATE/home.result")" "Skipped (new playback)" ;;
		esac
		: > "$root/requests"
		rm "$root/late_output" "$root/late_at" "$root/destination_started"
	done
	# A destination which starts between confirmations must win, even
	# if the original paused row still looks identical.
	(
		cp "$root/truehd" "$root/audio"
		waited=0
		# shellcheck disable=SC2329 # used by the candidate loop
		sleep() {
			waited=$((waited+1))
			if [ "$waited" = 2 ]; then cp "$root/plex-started" "$root/audio"; fi
		}
		check_home com.stremio.one tv.launcher
		[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "interrupted new bitstream"
		eq "$(cat "$STATE/home.result")" "Skipped (active HDMI bitstream)"
	)
	# A paused older player is still visible when the player we just
	# left takes a little longer to pause. Do not confuse this with an
	# already playing destination, even when both are the same format.
	for transition in active pausing; do
		cp "$root/ddp" "$root/audio"
		sed -e 's/DOLBY_TRUEHD/E_AC3_JOC/' -e 's/Dolby TrueHD/Dolby Digital Plus/' "$root/truehd" > "$root/second-ddp"
		case "$transition" in
		active) sed -e 's/0 are active/1 are active/' -e 's/ no / yes /' -e 's/ P / A /' "$root/second-ddp" ;;
		pausing) sed 's/ P / p /' "$root/second-ddp" ;;
		esac >> "$root/audio"
		(
			waited=0
			# shellcheck disable=SC2329 # playback continues through the first poll
			sleep() {
				waited=$((waited+1))
				if [ "$waited" = 2 ]; then cat "$root/ddp" "$root/second-ddp" > "$root/audio"; fi
			}
			printf '[0,com.stremio.one/.Video,resume]\n[0,com.plexapp.android/.Player,resume]\n' | read_activities
		)
		eq "$(cat "$root/requests")" "/system/bin PausedTrack 50 81 com.stremio.one"
		: > "$root/requests"
		rm "$STATE/home.attempt"
	done
	for head in 00020A0F 00020A0F 00042B00; do
		sed -e 's/Usg CT$/Usg CT  G db  L dB  R dB  VS dB   Server FrmCnt  FrmRdy/' \
			-e "/109 P /s/$/     0     0     0     0  $head  384000  0/" "$root/truehd" > "$root/audio"
		check_home com.stremio.one tv.launcher
	done
	eq "$(wc -l < "$root/requests")" 2
	! grep -Eq '00020A0F|00042B00|com.plexapp|com.stremio' "$STATE/home.attempt" "$STATE/home.result" "$LOG" || die "leaked track"
	rm "$STATE/home.attempt"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
	cp "$root/sample" "$root/audio"
	cp "$root/home-task" "$root/tasks"
	: > "$root/requests"
)
echo "Two paused players, both switch directions, late pause, active destination, seek fallback and rapid resume passed"
