# shellcheck shell=busybox
cat > "$root/sample" <<'EOF'
Output thread 0xaa, name AudioOut_15, tid 200, type 1 (DIRECT):
  Standby: no
  HAL format: 0xe000000 (AUDIO_FORMAT_DOLBY_TRUEHD)
  Output devices: 0x400 (AUDIO_DEVICE_OUT_HDMI)
  1 Tracks of which 0 are active
    Type     Id Active Client Session Port Id S  Flags   Format Chn mask  SRate ST Usg CT
             12     no     42      73     101 P  0x000 0E000000 0000063F  48000  3   1  1
EOF
cp "$root/sample" "$root/audio"

app=org.other.tv
printf '%s:video\000' "$app" > "$PROC/42/cmdline"
mkdir "$PROC/50"
printf 'second.app\000' > "$PROC/50/cmdline"
cp "$root/tasks" "$root/home-task"
cat > "$root/mixer" <<'EOF'
Output thread 0xb, type 0 (MIXER):
  Standby: no
  HAL format: 0x1 (AUDIO_FORMAT_PCM_16_BIT)
  Output devices: 0x400 (AUDIO_DEVICE_OUT_HDMI)
  1 Tracks of which 1 are active
    Type     Id Active Client Session Port Id S  Flags   Format Chn mask  SRate ST Usg CT
             65    yes    142     337     143 A  0x000 00000001 00000003  48000  3   1  3
EOF
sed 's/(DIRECT)/(OFFLOAD)/' "$root/sample" > "$root/offload"
echo '73 ENUM 1 Audio I2S to HDMITX Format   Stereo PCM, DTS, > Dolby TrueHD, DTS-HD MA,' >> "$root/offload"
sed -e 's/DOLBY_TRUEHD/E_AC3_JOC/' -e 's/(DIRECT)/(OFFLOAD)/' "$root/sample" > "$root/plex"
cat >> "$root/plex" <<'EOF'
14 ENUM 1 Audio spdif format   Stereo PCM, DTS, > Dolby Digital Plus, DTS-HD MA,
73 ENUM 1 Audio I2S to HDMITX Format   > Stereo PCM, DTS, Dolby Digital Plus, Dolby TrueHD,
EOF
