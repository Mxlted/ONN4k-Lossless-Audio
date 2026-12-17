# shellcheck shell=busybox
eq "$(paused_output)" "42 73 101"
paused_output diagnose | grep -q 'readable, active output=no, paused HDMI matches=1' || die "diagnostic"
if paused_output diagnose | grep -q '42 73'; then die "diagnostic exposed client details"; fi
for change in 's/ no / yes /' 's/ P / A /' 's/ P / p /' 's/Standby: no/Standby: yes/' \
	's/DIRECT/MIXER/' 's/HDMI/BLUETOOTH_A2DP/' 's/DOLBY_TRUEHD/PCM_16_BIT/' 's/Port Id/unknown/'; do
	sed "$change" "$root/sample" > "$root/audio"
	eq "$(paused_output)" ""
done
cat "$root/sample" "$root/sample" > "$root/audio"
eq "$(paused_output)" ""
cat "$root/sample" > "$root/audio"
printf 'Output thread 0xb (MIXER):\n  1 Tracks of which 1 are active\n' >> "$root/audio"
eq "$(paused_output)" ""

# Run the full activity stream for unrelated apps with different codecs.
for pair in "com.stremio.one:DOLBY_TRUEHD" "com.plexapp.android:E_AC3_JOC" "org.example.player:E_AC3_JOC" "org.other.tv:DTS_HD"; do
	app=${pair%:*}
	sed "s/DOLBY_TRUEHD/${pair#*:}/" "$root/sample" > "$root/audio"
	printf '%s:video\000' "$app" > "$PROC/42/cmdline"
	printf '[0,%s/.Video,resume]\n[0,tv.launcher/.Home,resume]\n[0,tv.launcher/.Home,resume]\n' "$app" > "$root/events"
	: > "$root/requests"
	rm -f "$STATE/home.attempt"
	read_activities < "$root/events"
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $app"
done
eq "$(cat "$STATE/home.result")" "PCM requested, release unconfirmed"
read_activities < "$root/events"
eq "$(wc -l < "$root/requests")" 1
echo 130.20 800.00 > "$PROC/uptime"
touch "$root/proxy_error"
read_activities < "$root/events"
eq "$(cat "$STATE/home.result")" "Android player API unavailable"
read_activities < "$root/events"
eq "$(wc -l < "$root/requests")" 2
rm "$root/proxy_error"

# A declined request only cools down that PID/session/port. Switching back
# within 30 seconds must not forget the first player's cooldown either.
echo 145.00 800.00 > "$PROC/uptime"
sed -e 's/42 /50 /' -e 's/73 /81 /' -e 's/101 /109 /' "$root/sample" > "$root/audio"
check_home second.app tv.launcher
eq "$(tail -n 1 "$root/requests")" "/system/bin PausedTrack 50 81 second.app"
cp "$root/sample" "$root/audio"
check_home "$app" tv.launcher
eq "$(wc -l < "$root/requests")" 3
sed 's/73 /85 /' "$root/sample" > "$root/audio"
check_home "$app" tv.launcher
eq "$(tail -n 1 "$root/requests")" "/system/bin PausedTrack 42 85 $app"
sed 's/101 /110 /' "$root/sample" > "$root/audio"
check_home "$app" tv.launcher
eq "$(wc -l < "$root/requests")" 5
if grep -Eq '42 73|50 81|second.app' "$STATE/home.attempt"; then die "saved track IDs"; fi
echo 180.00 800.00 > "$PROC/uptime"
if home_cooling_down; then die "expired cooldown reported active"; fi
echo "Independent Home cooldowns for players, sessions and ports passed"

# Launcher sounds can briefly keep another output active. Require two
# matching quiet observations afterward, on this one Home transition.
for busy_at in 1 2; do
	cp "$root/sample" "$root/audio"
	: > "$root/requests"
	: > "$root/busy-waits"
	(
		# shellcheck disable=SC2329 # called by check_home
		sleep() {
			echo wait >> "$root/busy-waits"
			waited=$(wc -l < "$root/busy-waits")
			if [ "$waited" = "$busy_at" ]; then
				printf 'Output thread 0xb (MIXER):\n  1 Tracks of which 1 are active\n' >> "$root/audio"
			fi
			if [ "$waited" = 3 ]; then cp "$root/sample" "$root/audio"; fi
			if [ "$waited" -le 4 ] && [ -s "$root/requests" ]; then die "early stop"; fi
		}
		read_activities < "$root/events"
	)
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $app"
	eq "$(wc -l < "$STATE/home.attempt")" 1
	rm "$STATE/home.attempt"
done
: > "$root/requests"
printf 'Output thread 0xb (MIXER):\n  1 Tracks of which 1 are active\n' >> "$root/audio"
(
	waited=0
	# shellcheck disable=SC2329 # called by check_home
	sleep() { printf '%s\n' "$1" >> "$root/checks"; }
	read_activities < "$root/events"
	eq "$(wc -l < "$root/checks")" 6
)
eq "$(cat "$STATE/home.result")" "Skipped (active output)"
(
	waited=0
	# shellcheck disable=SC2329 # called by check_home
	sleep() {
		waited=$((waited+1))
		echo wait >> "$root/pip-waits"
		if [ "$waited" = 2 ]; then
			cp "$root/sample" "$root/audio"
			echo "Task mode=pinned" >> "$root/tasks"
		fi
	}
	read_activities < "$root/events"
	eq "$(wc -l < "$root/pip-waits")" 2
)
sed -i '$d' "$root/tasks"
[ ! -s "$root/requests" ] || die "stop during active audio or PiP"
echo "Bounded Home follow-ups and foreground rechecks passed"
: > "$root/requests"
check_home wrong.app tv.launcher
touch "$STATE/disable_home_recovery"
check_home "$app" tv.launcher
rm "$STATE/disable_home_recovery"
echo "Task mode=pinned" >> "$root/tasks"
check_home "$app" tv.launcher
sed -i '$d' "$root/tasks"
echo 1 > "$root/mode"
check_home "$app" tv.launcher
echo 3 > "$root/mode"
# Playback restarts between observations.
(
	waited=0
	# shellcheck disable=SC2329 # used inside check_home
	sleep() { waited=$((waited+1)); if [ "$waited" = 2 ]; then sed -i 's/ P / A /' "$root/audio"; fi; }
	check_home "$app" tv.launcher
)
[ ! -s "$root/requests" ] || die "unexpected stop request"
if grep -Eq 'stremio|plexapp|other.tv|example.player|tv.launcher|42 73' "$LOG" "$STATE/home.result"; then
	die "saved client information"
fi
printf 'DUMP TIMEOUT\n' >> "$root/audio"
eq "$(paused_output initial)" unavailable
cp "$root/sample" "$root/audio"
cat "$root/sample" >> "$root/audio"
eq "$(paused_output initial)" multiple
cp "$root/sample" "$root/audio"
echo "Multi-player Home transitions and exclusions passed"

for change in pcm unloaded late-unload partial late-pcm late-auto late-manual late-always \
	late-offline late-error late-invalid late-disabled; do
	echo "$change" > "$root/race"
	: > "$root/samples"
	check_home "$app" tv.launcher
	[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "$change still dispatched"
	case "$change" in
	pcm|unloaded) eq "$(wc -l < "$root/samples")" 3 ;;
	*) eq "$(wc -l < "$root/samples")" 4 ;;
	esac
	case "$change" in
	late-pcm|late-auto|late-manual|late-always) eq "$(cat "$STATE/home.result")" "Skipped (Passthrough not selected)" ;;
	late-offline|late-error|late-invalid) eq "$(cat "$STATE/home.result")" "Skipped (mode unavailable)" ;;
	esac
	rm -f "$root/binder_down" "$root/failed_read" "$STATE/disable_home_recovery"
	echo 3 > "$root/mode"
	echo 't9015rate 1' > "$PROC/modules"
done
# The same guard applies before silent PCM after a seek. The original
# seek still counts as one attempt even if its fallback is cancelled.
cp "$root/offload" "$root/after_seek"
for change in retry-pcm retry-offline retry-error; do
	echo "$change" > "$root/race"
	: > "$root/samples"
	cp "$root/sample" "$root/audio"
	check_home "$app" tv.launcher
	eq "$(cat "$root/requests")" "/system/bin PausedTrack 42 73 $app"
	eq "$(wc -l < "$root/samples")" 7
	eq "$(wc -l < "$STATE/home.attempt")" 1
	case "$change" in
	retry-pcm) eq "$(cat "$STATE/home.result")" "Skipped (Passthrough not selected)" ;;
	*) eq "$(cat "$STATE/home.result")" "Skipped (mode unavailable)" ;;
	esac
	: > "$root/requests"
	rm -f "$root/binder_down" "$root/failed_read" "$STATE/home.attempt"
	echo 3 > "$root/mode"
done
rm "$root/race" "$root/after_seek"
cp "$root/sample" "$root/audio"
[ ! -s "$root/modes" ] || die "Home changed the user's mode"
echo "Home cancels changes during the last audio dump on initial and post-seek requests"
cp "$root/tasks" "$root/launcher"
echo "$app" > "$root/return_during_read"
check_home "$app" tv.launcher
eq "$(wc -l < "$root/reads")" 2
[ ! -s "$root/requests" ] && [ ! -e "$STATE/home.attempt" ] || die "returned player still stopped"
grep -q 'foreground' "$STATE/home.result" || die "unreported return to player"
mv "$root/launcher" "$root/tasks"
rm "$root/return_during_read"
echo "Foreground change during final Binder read cancels recovery without cooldown"
