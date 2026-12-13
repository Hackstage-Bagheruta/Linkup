#!/usr/bin/env bash
# Encode a rendered PNG sequence into H.264 on the Windows/NVIDIA box, then bring the mp4 back.
#
#   encode-remote.sh --frames DIR --out FILE.mp4 --fps N [--cut NAME] [--gpu-cq N] [--no-fallback]
#
# Frames are always rendered here with the bundled headless Chromium; only the encode moves.
# If ssh, the GPU encoder or the disk budget is unavailable, this script says so loudly and
# falls back to local libx264 instead of failing the pipeline.
#
# The box, measured 2026-12-13 (see README.md "Remote encoder"):
#   host     Teodor@192.168.100.93  (AORUS-PERSONAL, Windows, cmd.exe default shell)
#   key      ~/.ssh/id_ed25519      (key only, no password)
#   gpu      NVIDIA GeForce RTX 2060 SUPER, 8 GB VRAM, driver 610.74
#   cpu/ram  AMD Ryzen 5 2600X / 8 GB
#   disk     C: has ~12 GB free     -> the real limit, not the GPU
#   ffmpeg   C:\Users\Teodor\AppData\Local\Microsoft\WinGet\Links\ffmpeg.exe (h264_nvenc, hevc_nvenc, av1_nvenc)
#   tar      C:\WINDOWS\system32\tar.exe (bsdtar, reads a tar stream on stdin)

set -uo pipefail

LU_REMOTE_HOST="${LU_REMOTE_HOST:-Teodor@192.168.100.93}"
LU_REMOTE_KEY="${LU_REMOTE_KEY:-$HOME/.ssh/id_ed25519}"
LU_REMOTE_BASE="${LU_REMOTE_BASE:-C:/Users/Teodor/AppData/Local/Temp}"
LU_REMOTE_MAX_BYTES="${LU_REMOTE_MAX_BYTES:-6000000000}"   # keep the remote working set under ~6 GB
LU_SSH_TIMEOUT="${LU_SSH_TIMEOUT:-10}"

frames=""; out=""; fps=""; cut="demo"; gpu_cq="21"; allow_fallback=1
while [ $# -gt 0 ]; do
  case "$1" in
    --frames) frames="${2:-}"; shift 2 ;;
    --out) out="${2:-}"; shift 2 ;;
    --fps) fps="${2:-}"; shift 2 ;;
    --cut) cut="${2:-}"; shift 2 ;;
    --gpu-cq) gpu_cq="${2:-}"; shift 2 ;;
    --no-fallback) allow_fallback=0; shift ;;
    *) echo "encode-remote: unknown argument: $1" >&2; exit 2 ;;
  esac
done

die() { echo "encode-remote: ERROR: $*" >&2; exit 1; }
say() { echo "encode-remote: $*"; }

[ -n "$frames" ] && [ -d "$frames" ] || die "--frames needs an existing directory"
[ -n "$out" ] || die "--out needs a path"
[ -n "$fps" ] || die "--fps needs a number"
mkdir -p "$(dirname "$out")"

first_png="$frames/00000.png"
[ -f "$first_png" ] || die "no 00000.png in $frames (the sequence must start at frame 0)"
frame_count=$(find "$frames" -maxdepth 1 -name '*.png' -printf '.' | wc -c)
[ "$frame_count" -gt 0 ] || die "no PNG frames in $frames"
frames_bytes=$(du -sb "$frames" | cut -f1)

ssh_opts=(-i "$LU_REMOTE_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new
          -o ConnectTimeout="$LU_SSH_TIMEOUT" -o ServerAliveInterval=15)

# ---- local libx264 fallback -------------------------------------------------------------
encode_local() {
  local reason="$1"
  echo "encode-remote: WARNING: ${reason}" >&2
  echo "encode-remote: falling back to local libx264 for '${cut}' (slower, same pixels)" >&2
  ffmpeg -hide_banner -loglevel error -y \
    -framerate "$fps" -i "$frames/%05d.png" \
    -c:v libx264 -preset medium -crf 20 -pix_fmt yuv420p -profile:v high -level 4.2 \
    -fps_mode passthrough -threads 4 \
    -colorspace bt709 -color_primaries bt709 -color_trc bt709 \
    -fflags +bitexact -flags:v +bitexact -map_metadata -1 -movflags +faststart \
    "$out" || return 1
  verify_output "local libx264"
}

# ---- verification: the frame count is the only thing that proves nothing was dropped -----
verify_output() {
  local how="$1"
  [ -f "$out" ] || { echo "encode-remote: ERROR: $how produced no file at $out" >&2; return 1; }
  local got
  got=$(ffprobe -v error -count_frames -select_streams v:0 \
        -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$out" 2>/dev/null | tr -d '\r')
  if [ "${got:-0}" != "$frame_count" ]; then
    echo "encode-remote: ERROR: frame count mismatch from ${how}: rendered ${frame_count}, encoded ${got:-0}" >&2
    return 1
  fi
  local dur
  dur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$out" 2>/dev/null | tr -d '\r')
  say "$(basename "$out") — ${got} frames, ${dur}s, $(du -h "$out" | cut -f1) via ${how}"
  return 0
}

# ---- preflight --------------------------------------------------------------------------
preflight() {
  if [ ! -f "$LU_REMOTE_KEY" ]; then echo "ssh key missing: $LU_REMOTE_KEY"; return 1; fi
  if ! ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" "echo ok" 2>/dev/null | tr -d '\r' | grep -q '^ok$'; then
    echo "cannot reach ${LU_REMOTE_HOST} over ssh (key $LU_REMOTE_KEY)"; return 1
  fi
  if ! ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" "ffmpeg -hide_banner -encoders 2>&1 | findstr h264_nvenc" 2>/dev/null | grep -q h264_nvenc; then
    echo "h264_nvenc is not offered by ffmpeg on ${LU_REMOTE_HOST}"; return 1
  fi
  if [ "$frames_bytes" -gt "$LU_REMOTE_MAX_BYTES" ]; then
    echo "sequence is $((frames_bytes / 1000000)) MB, over the ${LU_REMOTE_MAX_BYTES} B remote budget"
    return 1
  fi
  local free_gb
  free_gb=$(ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" \
    'powershell -NoProfile -Command "[math]::Round((Get-PSDrive C).Free/1GB,1)"' 2>/dev/null | tr -d '\r')
  case "$free_gb" in ''|*[!0-9.]*) echo "could not read free space on C:"; return 1 ;; esac
  # need the frames twice over (tar extract) plus headroom for the mp4
  if awk -v f="$free_gb" -v need="$((frames_bytes * 2 / 1000000000 + 1))" 'BEGIN{exit !(f < need)}'; then
    echo "C: has ${free_gb} GB free, need about ${need} GB"; return 1
  fi
  say "box reachable · h264_nvenc present · C: ${free_gb} GB free · sequence $((frames_bytes / 1000000)) MB"
  return 0
}

# ---- remote encode ----------------------------------------------------------------------
remote_dir="${LU_REMOTE_BASE}/${cut}-$$"
cleaned=0
cleanup_remote() {
  [ "$cleaned" = 1 ] && return 0
  cleaned=1
  ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" "cmd /c rmdir /s /q \"$(echo "$remote_dir" | tr '/' '\\')\"" >/dev/null 2>&1
  return 0
}
trap 'cleanup_remote' EXIT INT TERM

encode_remote() {
  say "staging ${frame_count} frames to ${LU_REMOTE_HOST}:${remote_dir}"
  ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" "cmd /c mkdir \"$(echo "$remote_dir" | tr '/' '\\')\"" >/dev/null 2>&1

  # single stream, no intermediate archive: tar on stdin, bsdtar on the Windows side
  if ! tar -cf - -C "$frames" . \
      | ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" "tar -xf - -C \"$(echo "$remote_dir" | tr '/' '\\')\""; then
    echo "copying the sequence failed"; cleanup_remote; return 1
  fi

  # A .bat written on this side and run on the box: no nested-quote games over ssh.
  # % is doubled because a batch file needs %%05d for an ffmpeg pattern.
  local bat
  bat=$(mktemp "${TMPDIR:-/tmp}/lu-encode-XXXXXX.bat")
  cat > "$bat" <<BAT
@echo off
cd /d "%~dp0"
ffmpeg -hide_banner -loglevel warning -y ^
 -framerate ${fps} -i "%%05d.png" ^
 -c:v h264_nvenc -preset p5 -rc vbr -cq ${gpu_cq} -b:v 0 ^
 -pix_fmt yuv420p -profile:v high -fps_mode passthrough ^
 -colorspace bt709 -color_primaries bt709 -color_trc bt709 ^
 -movflags +faststart "${cut}.mp4"
if errorlevel 1 exit /b 1
exit /b 0
BAT
  scp -q -i "$LU_REMOTE_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    "$bat" "${LU_REMOTE_HOST}:${remote_dir}/encode.bat"
  rm -f "$bat"

  say "encoding on the RTX 2060 SUPER (h264_nvenc, preset p5, rc vbr, cq ${gpu_cq})"
  if ! ssh "${ssh_opts[@]}" "$LU_REMOTE_HOST" "cmd /c \"$(echo "$remote_dir" | tr '/' '\\')\\encode.bat\""; then
    echo "remote ffmpeg failed"; cleanup_remote; return 1
  fi

  scp -q -i "$LU_REMOTE_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    "${LU_REMOTE_HOST}:${remote_dir}/${cut}.mp4" "$out" || { cleanup_remote; return 1; }
  cleanup_remote
  verify_output "remote h264_nvenc"
}

if preflight; then
  if ! encode_remote; then
    [ "$allow_fallback" = 1 ] || die "remote encode failed and --no-fallback was given"
    encode_local "remote encode failed for '${cut}'" || exit 1
  fi
else
  [ "$allow_fallback" = 1 ] || die "remote box unavailable and --no-fallback was given"
  encode_local "remote encoder unavailable for '${cut}'" || exit 1
fi

exit 0
