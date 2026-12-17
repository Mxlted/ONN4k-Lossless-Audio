# Sourced by service.sh after boot. Prepare everything before changing live audio.
HELPER=$MODDIR/kernel/t9015rate.ko
. "$MODDIR/common/dtshd.sh"

# Bind only the finished inode. A failed copy, label or rename must never
# expose a partially written file, including on a second service invocation.
finalize() {
	chmod 0644 "$1.new" && chcon "u:object_r:$2:s0" "$1.new" && mv -f "$1.new" "$1"
}

stage_hal() {
	local src expected
	case "$(file_hash "$AUDIO_HAL")" in
	"$HAL_STOCK_CA") src=audio.primary.amlogic.patched.so; expected=$HAL_PATCHED_CA ;;
	"$HAL_STOCK_US") src=audio.primary.amlogic.patched.us.so; expected=$HAL_PATCHED_US ;;
	*) return 1 ;;
	esac
	cp "$MODDIR/hal/$src" "$GEN_HAL.new" &&
		[ "$(file_hash "$GEN_HAL.new")" = "$expected" ] &&
		finalize "$GEN_HAL" vendor_file
}

policy_complete() {
	"$BB" awk -v verify=1 -f "$MODDIR/common/policy.awk" "$1"
}

make_policy() {
	"$BB" awk -f "$MODDIR/common/policy.awk" "$POLICY" > "$GEN_POLICY.new" &&
		policy_complete "$GEN_POLICY.new" && finalize "$GEN_POLICY" vendor_configs_file
}

make_aml_config() {
	cat > "$GEN_AML_CONFIG.new" <<-'EOF' || return 1
	{
	    "HDMITX_Src_Select": 4,
	    "HDMITX_Multi_CH_Src_Select": 3,
	    "HDMITX_HBR_Src_Select": 3,
	    "Passthrough_Audio_Config": 1,
	    "Dolby_DRC_Audio_Config": 1,
	    "Dts_DRC_Audio_Config": 1
	}
	EOF
	finalize "$GEN_AML_CONFIG" vendor_configs_file
}

stack_stopped() {
	[ "$(getprop init.svc.droidaudio)" = stopped ] &&
		[ "$(getprop init.svc.audioserver)" = stopped ] &&
		[ "$(getprop init.svc.vendor.audio-hal)" = stopped ]
}

log_audio_state() {
	local name status details=""
	for name in droidaudio audioserver vendor.audio-hal; do
		status=$(getprop "init.svc.$name")
		details="$details $name=${status:-unknown}/$(service_pid "$name" || echo unknown)"
	done
	log "$1:$details"
}

# jarvis2's audioserver.rc explicitly starts the HAL when audioserver
# stops. A queued start can land after our stop command has returned.
# Never absorb a restart during a bind, or start over a running HAL.
confirm_stopped() {
	stack_stopped && return 0
	log_audio_state "Unexpected service state $1"
	[ "$HAL_RESTOPPED" = 0 ] &&
		[ "$(getprop init.svc.droidaudio)" = stopped ] &&
		[ "$(getprop init.svc.audioserver)" = stopped ] &&
		[ "$(getprop init.svc.vendor.audio-hal)" = running ] || return 1
	HAL_RESTOPPED=1
	EARLY_HAL=$(service_pid vendor.audio-hal) || EARLY_HAL=
	log "Stopping the automatically restarted audio HAL once"
	stop_service vendor.audio-hal || return 1
	sleep 1
	stack_stopped
}

bind_owned() {
	unmounted "$2" && stack_stopped || return 1
	# Record the candidate before entering mount. A signal trap may run
	# immediately on return, even when the bind succeeded. These are fixed
	# absolute paths without spaces or colons. Verify ownership on rollback.
	BOUND="$1:$2 $BOUND"
	"$BB" nsenter -t 1 -m -- "$SYS/mount" --bind "$1" "$2" || return 1
	stack_stopped && mount_matches "$1" "$2"
}

# Where init exposes the PID and procfs permits it, check the running
# process's view too. A private mount namespace can differ from PID 1.
hal_view_matches() {
	local pid pair src target
	if ! pid=$(service_pid vendor.audio-hal) || [ ! -d "$PROC/$pid/root" ]; then
		log "HAL process view unavailable, verified stopped startup and PID 1 mounts"
		return 0
	fi
	for pair in $BOUND; do
		src=${pair%%:*}
		target=${pair#*:}
		"$BB" test "$src" -ef "$PROC/$pid/root$target" || return 1
	done
	[ "$(service_pid vendor.audio-hal)" = "$pid" ]
}

stop_service() {
	local i=0
	"$SYS/stop" "$1" 2>> "$LOG"
	while [ "$i" -lt 5 ]; do
		[ "$(getprop "init.svc.$1")" = stopped ] && return 0
		sleep 1
		i=$((i+1))
	done
	return 1
}

fresh_hal_pid() {
	local prior
	for prior in "$@"; do
		[ -z "$prior" ] && continue
		[ -n "$READY_HAL" ] && [ "$READY_HAL" != "$prior" ] || return 1
	done
	return 0
}

wait_audio() {
	local i=0 stale=0
	while [ "$i" -lt 30 ]; do
		if audio_ready && droidaudio_running; then
			sleep 2
			if audio_ready && droidaudio_running; then
				READY_HAL=$(service_pid vendor.audio-hal) || READY_HAL=
				READY_SERVER=$(service_pid audioserver) || READY_SERVER=
				# init can publish running before its new debug PID. Never
				# accept a stale PID, but allow the property to catch up.
				if fresh_hal_pid "$@"; then break; fi
				stale=$((stale+1))
				if [ "$stale" -ge 3 ]; then
					log_audio_state "Fresh HAL PID unavailable"
					return 1
				fi
			fi
		fi
		sleep 1
		i=$((i+1))
	done
	[ "$i" -lt 30 ] || { log_audio_state "AudioFlinger readiness timed out"; return 1; }
	i=0
	while [ "$i" -lt 20 ]; do
		if droidaudio_running && digital_mode_get >/dev/null; then
			audio_ready && return 0
		fi
		sleep 1
		i=$((i+1))
	done
	log_audio_state "DroidAudio readiness timed out"
	return 1
}

start_audio() {
	local service
	stack_stopped || { log_audio_state "Stack changed before start"; return 1; }
	# Even an unavailable AudioFlinger must not prevent a DroidAudio
	# start request. Check the combined result after all three requests.
	for service in vendor.audio-hal audioserver droidaudio; do
		"$SYS/start" "$service" 2>> "$LOG" || log "$service start request failed"
	done
	wait_audio "$@"
}

stop_for_apply() {
	# Record before sending stop so a signal between the command and its
	# readback can also unwind. Prepending gives us reverse startup order.
	STOP_REQUESTS="$1 $STOP_REQUESTS"
	stop_service "$1"
}

resume_before_switch() {
	local service restarted=0
	for service in $STOP_REQUESTS; do
		if [ "$(getprop "init.svc.$service")" != running ]; then
			"$SYS/start" "$service" 2>> "$LOG" || log "$service resume request failed"
			restarted=1
		fi
	done
	if [ "$restarted" = 1 ]; then
		wait_audio && rollback_selection
	else
		return 0
	fi
}

# Status 2 signals a visible replacement HAL. A single replacement can
# be checked from scratch before we decide what a mode change means.
same_processes() {
	local pid
	if [ -n "$READY_HAL" ]; then
		pid=$(service_pid vendor.audio-hal) || return 1
		[ "$pid" = "$READY_HAL" ] || return 2
	fi
	[ -z "$READY_SERVER" ] || [ "$READY_SERVER" = "$(service_pid audioserver)" ]
}

services_stable() {
	local i=0
	while [ "$i" -lt 5 ]; do
		sleep 1
		audio_ready && droidaudio_running || return 1
		same_processes || return $?
		i=$((i+1))
	done
	digital_mode_get >/dev/null
}

restore_prop() {
	[ "$(getprop "$1")" != "$2" ] || return 0
	if [ -n "$2" ]; then
		resetprop "$1" "$2"
	else
		resetprop --delete "$1"
	fi
	[ "$(getprop "$1")" = "$2" ]
}

# Allow a queued vendor write to catch up. During rollback, our own
# earlier request cannot count as an independent user preference.
confirm_selection() {
	local desired=$1 previous=$2 i=0
	CONFIRMED_MODE=
	while [ "$i" -lt 6 ]; do
		if CONFIRMED_MODE=$(digital_mode_get); then
			[ "$CONFIRMED_MODE" != "$desired" ] || return 0
			[ "$CONFIRMED_MODE" = "$previous" ] || [ "$CONFIRMED_MODE" = "${3:-}" ] || return 0
		fi
		i=$((i+1))
		if [ "$i" -lt 6 ]; then sleep 1; fi
	done
	return 1
}

# The user switched to a third mode while our first write was still in
# flight. If it lands late, put back the most recent independent choice.
settle_preference() {
	local current i=0
	while [ "$i" -lt 12 ]; do
		sleep 1
		same_processes || return 1
		current=$(digital_mode_get) || return 1
		if [ "$current" = "$REQUESTED_MODE" ]; then
			MODE_OUTSTANDING=0
			request_mode "$OLD_MODE" || log "User mode restore unconfirmed"
			confirm_selection "$OLD_MODE" "$current"
			return $?
		fi
		OLD_MODE=$current CONFIRMED_MODE=$current
		i=$((i+1))
	done
	return 0
}

rollback_selection() {
	local current i=0
	# An intermediate Auto after restarting DroidAudio is not proof that
	# a queued write has run. Wait for the exact request before undoing it.
	while [ "$i" -lt 12 ]; do
		if current=$(digital_mode_get); then
			if [ "$MODE_OUTSTANDING" = 0 ] || [ "$current" = "$REQUESTED_MODE" ]; then break; fi
			case "$current" in 0|2|4) OLD_MODE=$current ;; esac
		fi
		sleep 1
		i=$((i+1))
	done
	if [ "$i" = 12 ]; then
		log "Cannot confirm that the original mode request settled"
		return 1
	fi
	[ "$current" != "$OLD_MODE" ] || return 0
	# PCM, Manual or Always selected during rollback belong to the user.
	case "$current" in 0|2|4) [ "$current" = "$REQUESTED_MODE" ] || [ "$current" = "$OLD_MODE" ] || return 0 ;; esac
	if ! request_mode "$OLD_MODE"; then
		log "Rollback mode request unconfirmed"
	fi
	confirm_selection "$OLD_MODE" "$current" "$REQUESTED_MODE" || return 1
	sleep 1
	current=$(digital_mode_get) || return 1
	[ "$current" = "$CONFIRMED_MODE" ] || [ "$current" = "$OLD_MODE" ]
}

rollback() {
	local pair src target service errors=0
	log "rolling back"
	if [ "$AUDIO_TOUCHED" = 0 ]; then
		resume_before_switch
		return $?
	fi
	for service in droidaudio audioserver vendor.audio-hal; do
		if ! stop_service "$service"; then
			log "$service stop timed out"
			errors=1
		fi
	done
	# Do not change mounts or unload the helper beneath a live stack.
	[ "$errors" = 0 ] || return 1
	HAL_RESTOPPED=0
	sleep 1
	confirm_stopped "before rollback" || return 1
	for pair in $BOUND; do
		src=${pair%%:*}
		target=${pair#*:}
		if [ ! -r "$PROC/1/mounts" ]; then
			log "cannot verify mount at $target"
			errors=1
			continue
		fi
		mounted "$target" || continue
		stack_stopped || return 1
		# Check device and inode in the same namespace as the bind. Never
		# undo a foreign mount that appeared after our preflight.
		if ! "$BB" nsenter -t 1 -m -- "$BB" test "$src" -ef "$target"; then
			log "mount at $target does not match staged file"
			errors=1
		elif ! "$BB" nsenter -t 1 -m -- "$SYS/umount" "$target"; then
			log "could not unmount $target"
			errors=1
		fi
	done
	stack_stopped || return 1
	if [ "$PROPS_TOUCHED" = 1 ]; then
		restore_prop "$TRUEHD_PROP" "$OLD_TRUEHD" || errors=1
		restore_prop "$FORCEDDP_PROP" "$OLD_FORCEDDP" || errors=1
	fi
	if [ "$LOADED" = 1 ] && helper_loaded; then
		"$SYS/rmmod" t9015rate || errors=1
		if helper_loaded; then errors=1; fi
	fi
	# Even a successful umount may leave another layer visible. Only
	# grep's "no match" result proves absence in a readable table.
	for target in "$AUDIO_HAL" "$POLICY" "$AML_CONFIG" "$AMLADECS" "$DTS_LIB"; do
		if ! unmounted "$target"; then
			log "cannot confirm removal of $target"
			errors=1
		fi
	done
	[ "$errors" = 0 ] || return 1
	start_audio || return 1
	rollback_selection || errors=1
	if [ "$errors" = 0 ]; then rm -f "$STATE/refresh.pending" || errors=1; fi
	[ "$errors" = 0 ]
}

fail() {
	local reason=$1
	trap '' HUP INT TERM
	log "FAILED: $reason"
	if [ -n "$ATTEMPT_KEY" ]; then
		if write_marker "$FAILED_BUILD" "$ATTEMPT_KEY"; then
			reason="$reason. Check log, then tap Action and reboot to retry"
		else
			touch "$MODDIR/disable"
			reason="$reason. Could not record failure, disabled"
		fi
	fi
	if [ "$ARMED" = 1 ]; then
		if rollback; then
			[ "$SAVED_NOW" = 0 ] || rm -f "$ORIGINAL_MODE"
			rm -f "$PENDING"
		else
			reason="$1. Rollback incomplete. Disabled, reboot before retrying"
			touch "$MODDIR/disable"
		fi
	fi
	overlay_set disable
	set_status "Inactive: $reason. Log: $LOG"
	exit 1
}

restore_inactive_mode() {
	local saved i=0 interrupted_refresh=0
	[ -r "$ORIGINAL_MODE" ] || return 0
	saved=$(cat "$ORIGINAL_MODE")
	if refresh_pending; then interrupted_refresh=1; fi
	while [ "$i" -lt 10 ]; do
		if restore_mode "$saved" "$interrupted_refresh"; then
			rm -f "$STATE/refresh.pending"
			return 0
		fi
		sleep 2
		i=$((i+1))
	done
	log "Could not restore the pre-module output mode"
}

apply_main() {
	local boot=$1 target base="" need_policy=0 need_config=0 hd=0 actual="" desired=3 initial current observed old_pid
	ARMED=0 LOADED=0 AUDIO_TOUCHED=0 STOP_REQUESTS="" PROPS_TOUCHED=0 BOUND=
	HAL_RESTOPPED=0 EARLY_HAL=
	MODE_OUTSTANDING=0 REQUESTED_MODE=
	ATTEMPT_KEY="" SAVED_NOW=0
	log "---- boot $(getprop ro.boot.bootreason)"
	if [ -f "$PENDING" ]; then
		# A concurrent launch must never disable a running apply.
		[ "$(cat "$PENDING")" != "$boot" ] || return 1
		touch "$MODDIR/disable"
		rm -f "$PENDING"
		if compat_check; then restore_inactive_mode; fi
		fail "Previous boot interrupted during apply. Re-enable in Magisk to retry"
	fi
	if locked_out; then
		fail "Previous apply failed on this firmware. Check log, then tap Action and reboot to retry"
	fi
	compat_check || fail "$COMPAT_REASON"
	command -v resetprop >/dev/null || fail "resetprop not found"
	[ -r "$PROC/1/mounts" ] || fail "cannot inspect boot mounts"
	for target in "$AUDIO_HAL" "$POLICY" "$AML_CONFIG" "$AMLADECS" "$DTS_LIB"; do
		if ! unmounted "$target"; then
			fail "conflicting mount at $target"
		fi
	done

	# Only a first install defaults to Passthrough. Older v2.2 installs have
	# a log but no original_mode snapshot. Detect them before staging new files.
	local configured=0
	if [ -f "$ORIGINAL_MODE" ] || { [ -s "$GEN_HAL" ] && grep -q 'DroidAudio mode set' "$LOG"; }; then
		configured=1
	fi
	ATTEMPT_KEY=$(build_key)
	stage_hal || fail "could not verify and stage the matching audio HAL"
	if ! policy_complete "$POLICY"; then
		make_policy || fail "unrecognized or incomplete audio policy"
		need_policy=1
	fi
	if ! grep -q Passthrough_Audio_Config "$AML_CONFIG"; then
		make_aml_config || fail "could not stage audio config"
		need_config=1
	fi
	if stage_dtshd; then
		hd=1
	else
		log "DTS-HD pair unavailable, keeping stock DTS libraries"
	fi

	# The post-boot delay alone cannot prove service readiness.
	local i=0
	until compat_runtime && audio_ready; do
		[ "$i" -lt 30 ] || fail "${COMPAT_REASON:-AudioFlinger not ready}"
		sleep 2
		i=$((i+1))
	done
	droidaudio_running || fail "cannot observe init.svc.droidaudio"
	initial=$(digital_mode_get) || fail "cannot read original DroidAudio mode"
	OLD_MODE=$initial
	if refresh_pending; then
		# A previous refresh may have been cut short by a reboot. Treat
		# only its temporary Auto as Passthrough, including on rollback.
		if [ "$initial" = 1 ]; then OLD_MODE=3; fi
		configured=1
	fi
	[ "$configured" = 0 ] || desired=$OLD_MODE
	OLD_TRUEHD=$(getprop "$TRUEHD_PROP")
	OLD_FORCEDDP=$(getprop "$FORCEDDP_PROP")
	[ -s "$HELPER" ] || fail "missing kernel helper"
	if ! helper_loaded; then
		base=$(t9015_data_base) || fail "cannot read codec data section"
	fi
	write_marker "$PENDING" "$boot" || fail "could not arm boot guard"
	ARMED=1
	trap 'fail "apply interrupted"' HUP INT TERM
	if [ ! -f "$ORIGINAL_MODE" ]; then
		write_marker "$ORIGINAL_MODE" "$OLD_MODE" || fail "could not save original sound mode"
		SAVED_NOW=1
	fi
	sync

	# Prove we can control DroidAudio before loading the helper or stopping
	# either working audio service. A Binder reply alone is insufficient.
	droidaudio_running || fail "DroidAudio disappeared before apply"
	stop_for_apply droidaudio || fail "could not stop DroidAudio"
	old_pid=$(service_pid vendor.audio-hal) || old_pid=
	stop_for_apply audioserver || fail "could not stop audioserver"
	stop_for_apply vendor.audio-hal || fail "could not stop audio HAL"
	sleep 1
	confirm_stopped "before switch" || fail "audio services restarted before switch"
	AUDIO_TOUCHED=1
	if [ -n "$base" ]; then
		LOADED=1
		if ! "$SYS/insmod" "$HELPER" data_base="$base" 2>/dev/null; then
			LOADED=0
			fail "kernel helper refused to load"
		fi
	fi
	# Keep the HAL from loading one half of the DTS pair during the switch.
	bind_owned "$GEN_HAL" "$AUDIO_HAL" || fail "HAL mount failed"
	if [ "$need_policy" = 1 ]; then
		bind_owned "$GEN_POLICY" "$POLICY" || fail "policy mount failed"
	fi
	if [ "$need_config" = 1 ]; then
		bind_owned "$GEN_AML_CONFIG" "$AML_CONFIG" || fail "audio config mount failed"
	fi
	if [ "$hd" = 1 ]; then
		bind_owned "$GEN_AMLADECS" "$AMLADECS" || fail "DTS-HD wrapper mount failed"
		bind_owned "$GEN_DTS_LIB" "$DTS_LIB" || fail "DTS-HD decoder mount failed"
	fi
	PROPS_TOUCHED=1
	if ! resetprop "$TRUEHD_PROP" true || ! resetprop "$FORCEDDP_PROP" false ||
	   [ "$(getprop "$TRUEHD_PROP")" != true ] || [ "$(getprop "$FORCEDDP_PROP")" != false ]; then
		fail "could not verify TrueHD properties"
	fi
	switch_complete "$need_policy" "$need_config" "$hd" || fail "audio mounts changed before restart"
	confirm_stopped "after switch" || fail "audio services restarted during switch"
	if [ "$HAL_RESTOPPED" = 1 ]; then
		switch_complete "$need_policy" "$need_config" "$hd" && helper_loaded &&
			[ "$(getprop "$TRUEHD_PROP")" = true ] && [ "$(getprop "$FORCEDDP_PROP")" = false ] ||
			fail "audio layout changed after early HAL restart"
	fi
	start_audio "$old_pid" "$EARLY_HAL" || fail "audio service restart failed"
	# Keep the original readiness PIDs through the mode write and final
	# checks. A replacement HAL may reset the mode between any two reads.
	local restarts=0 stable
	while :; do
		current=$(digital_mode_get) || fail "cannot read restarted DroidAudio mode"
		if [ "$current" != 1 ] && [ "$current" != "$desired" ] &&
		   { [ "$current" != "$initial" ] || [ "$restarts" != 0 ]; }; then
			OLD_MODE=$current desired=$current
		fi
		if [ "$desired" = 3 ] || [ "$current" != "$desired" ]; then
			REQUESTED_MODE=$desired MODE_OUTSTANDING=1
			if request_mode "$desired"; then
				log "Requested $(mode_name "$desired")"
			elif [ "$?" = 1 ]; then
				MODE_OUTSTANDING=0
			fi
			confirm_selection "$desired" "$current" || fail "DroidAudio did not accept $(mode_name "$desired")"
			if [ "$CONFIRMED_MODE" != "$desired" ]; then
				OLD_MODE=$CONFIRMED_MODE
				if [ "$MODE_OUTSTANDING" = 1 ] && [ "$current" != "$desired" ]; then
					settle_preference || fail "could not confirm new user selection"
				fi
				OLD_MODE=$CONFIRMED_MODE desired=$CONFIRMED_MODE
			fi
			MODE_OUTSTANDING=0
			sleep 1
		fi
		stable=0
		services_stable || stable=$?
		switch_complete "$need_policy" "$need_config" "$hd" || fail "audio mounts changed during startup"
		hal_view_matches || fail "running HAL does not see the staged files"
		if [ "$stable" = 0 ]; then
			observed=$(digital_mode_get) || fail "DroidAudio mode unavailable after restart"
			same_processes || stable=$?
		fi
		if [ "$stable" = 0 ]; then break; fi
		[ "$stable" = 2 ] && [ "$restarts" = 0 ] || fail "audio services unstable after restart"
		restarts=1
		log "HAL restarted during startup, rechecking the selected mode"
		wait_audio "$READY_HAL" || fail "replacement HAL did not settle"
		if ! switch_complete "$need_policy" "$need_config" "$hd" || ! hal_view_matches; then
			fail "replacement HAL files changed"
		fi
	done
	if [ "$observed" != "$desired" ]; then
		log "Keeping new output selection: $(mode_name "$observed")"
		OLD_MODE=$observed desired=$observed
	fi
	if [ "$desired" = 3 ]; then actual=$(hal_mode); fi
	same_processes || fail "audio services changed before commit"
	# Only the supervisor starts automatic refreshes, after apply commits.
	write_marker "$STATE/active_layout" "$need_policy $need_config $hd" || fail "cannot save audio mount layout"
	rm -f "$STATE/refresh.pending" || fail "cannot clear completed refresh"
	rm -f "$FAILED_BUILD" "$PENDING" || fail "could not clear boot guard"
	ARMED=0
	trap - HUP INT TERM
	if settings_overlay_compatible; then
		overlay_set enable || log "Settings overlay unavailable"
	else
		overlay_set disable
	fi
	set_output_status "$desired" "$actual"
}
