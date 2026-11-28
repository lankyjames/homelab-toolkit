#!/usr/bin/env bash
#
# vaapi-hevc-convert.sh - batch-convert AV1 (or other) SDR videos to HEVC using
# Intel VAAPI hardware encoding, so clients that cannot decode AV1 can direct
# play instead of forcing a CPU transcode on the media server.
#
# For every matching file the script:
#   1. probes the first video stream (codec, transfer, pixel format) and skips
#      anything that is not 8-bit SDR BT.709 or not one of the selected codecs;
#   2. encodes to a hidden temporary file next to the source (hevc_vaapi, CQP),
#      keeping all audio (re-encoded to AAC), subtitles, attachments, chapters
#      and metadata;
#   3. decodes the result completely to check it for errors;
#   4. renames it to <name><suffix> without overwriting anything;
#   5. deletes the original only when --delete-original is given.
# Temporary files are removed on failure and on Ctrl+C.

set -euo pipefail

readonly SCRIPT_NAME=${0##*/}

DIR=.
CODECS=av1
QP=24
DEVICE=/dev/dri/renderD128
DRIVER=iHD
AUDIO_BITRATE=192k
SUFFIX=.hevc.mkv
HW_DECODE=0
DELETE_ORIGINAL=0
RECURSIVE=0
DRY_RUN=0

TMP_FILE=""
COUNT_CONVERTED=0
COUNT_SKIPPED=0
COUNT_FAILED=0

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Convert SDR videos to HEVC with Intel VAAPI.

Options:
  -d, --dir DIR             Folder to process (default: current directory)
  -r, --recursive           Include subfolders
  -c, --codecs LIST         Comma-separated source codecs to convert, as
                            reported by ffprobe (default: $CODECS; e.g. av1,vp9)
  -q, --qp N                Constant QP for hevc_vaapi, 1-51 (default: $QP;
                            lower = higher quality, larger files)
      --device PATH         VAAPI render node (default: $DEVICE)
      --driver NAME         LIBVA_DRIVER_NAME (default: $DRIVER; empty = auto)
      --audio-bitrate RATE  AAC bitrate (default: $AUDIO_BITRATE)
      --suffix SUFFIX       Output suffix replacing the extension
                            (default: $SUFFIX)
      --hw-decode           Also decode on the GPU (only if vainfo lists a
                            decode profile for the source codec)
      --delete-original     Delete each source after its output is verified
  -n, --dry-run             Probe files and print the plan; change nothing
  -h, --help                Show this help

Requires ffmpeg and ffprobe built with VAAPI support and a working VAAPI
driver (check with: vainfo --display drm --device $DEVICE).
EOF
}

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }
plan() { printf 'PLAN: %s\n' "$*"; }
die() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit 1
}

need_arg() {
  [[ $2 -ge 2 ]] || die "option $1 requires an argument"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      -d | --dir)
        need_arg "$1" $#
        DIR=$2
        shift 2
        ;;
      -r | --recursive)
        RECURSIVE=1
        shift
        ;;
      -c | --codecs)
        need_arg "$1" $#
        CODECS=$2
        shift 2
        ;;
      -q | --qp)
        need_arg "$1" $#
        QP=$2
        shift 2
        ;;
      --device)
        need_arg "$1" $#
        DEVICE=$2
        shift 2
        ;;
      --driver)
        need_arg "$1" $#
        DRIVER=$2
        shift 2
        ;;
      --audio-bitrate)
        need_arg "$1" $#
        AUDIO_BITRATE=$2
        shift 2
        ;;
      --suffix)
        need_arg "$1" $#
        SUFFIX=$2
        shift 2
        ;;
      --hw-decode)
        HW_DECODE=1
        shift
        ;;
      --delete-original)
        DELETE_ORIGINAL=1
        shift
        ;;
      -n | --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        die "unknown option: $1"
        ;;
    esac
  done

  [[ -d $DIR ]] || die "directory not found: $DIR"
  [[ $QP =~ ^[0-9]+$ && $QP -ge 1 && $QP -le 51 ]] || die "--qp must be an integer from 1 to 51"
  [[ $CODECS =~ ^[a-z0-9_]+(,[a-z0-9_]+)*$ ]] || die "--codecs must be a comma-separated list such as av1,vp9"
  [[ $AUDIO_BITRATE =~ ^[0-9]+[kKmM]?$ ]] || die "--audio-bitrate must look like 192k"
  [[ $SUFFIX == *.mkv ]] || die "--suffix must end in .mkv"
}

# Return 0 if codec $1 is in the comma-separated CODECS list.
codec_selected() {
  local codec=$1 c
  local -a list
  IFS=, read -r -a list <<<"$CODECS"
  for c in "${list[@]}"; do
    [[ $c == "$codec" ]] && return 0
  done
  return 1
}

# Decide whether a probed stream should be converted. Prints a skip reason and
# returns 1 when it should not.
check_stream() {
  local codec=$1 transfer=$2 pix_fmt=$3
  if ! codec_selected "$codec"; then
    printf 'codec %s not selected' "${codec:-unknown}"
    return 1
  fi
  if [[ $transfer != bt709 ]]; then
    printf 'HDR or unconfirmed SDR (color_transfer=%s)' "${transfer:-unknown}"
    return 1
  fi
  if [[ $pix_fmt =~ (10|12)(le|be)?$ ]]; then
    printf 'high bit depth (pix_fmt=%s)' "$pix_fmt"
    return 1
  fi
  return 0
}

# Print subtitle codec option for a source: MP4-family text subtitles
# (mov_text) cannot be stream-copied into Matroska, so convert them to SRT.
subtitle_codec_for() {
  case ${1,,} in
    *.mp4 | *.m4v | *.mov) printf 'srt' ;;
    *) printf 'copy' ;;
  esac
}

# Build the ffmpeg encode command into FFMPEG_CMD. $1 source, $2 output.
build_encode_cmd() {
  local src=$1 out=$2
  FFMPEG_CMD=(nice -n 10 ffmpeg -nostdin -hide_banner -y)
  if [[ $HW_DECODE -eq 1 ]]; then
    FFMPEG_CMD+=(-hwaccel vaapi -hwaccel_device "$DEVICE" -hwaccel_output_format vaapi -i "$src")
  else
    FFMPEG_CMD+=(-vaapi_device "$DEVICE" -i "$src" -vf 'format=nv12,hwupload')
  fi
  FFMPEG_CMD+=(
    -map 0:v:0 -map '0:a?' -map '0:s?' -map '0:t?'
    -map_metadata 0 -map_chapters 0
    -c:v hevc_vaapi -rc_mode CQP -qp "$QP"
    -color_primaries bt709 -color_trc bt709 -colorspace bt709
    -c:a aac -b:a "$AUDIO_BITRATE"
    -c:s "$(subtitle_codec_for "$src")" -c:t copy
    "$out"
  )
}

build_verify_cmd() {
  VERIFY_CMD=(nice -n 10 ffmpeg -nostdin -hide_banner -v error -xerror -i "$1" -map 0:v:0 -map '0:a?' -f null -)
}

probe() {
  # Prints "codec transfer pix_fmt" for the first video stream.
  local src=$1 key value codec="" transfer="" pix_fmt=""
  while IFS='=' read -r key value; do
    case $key in
      codec_name) codec=$value ;;
      color_transfer) transfer=$value ;;
      pix_fmt) pix_fmt=$value ;;
    esac
  done < <(ffprobe -v error -select_streams v:0 \
    -show_entries stream=codec_name,color_transfer,pix_fmt \
    -of default=noprint_wrappers=1 "$src")
  [[ -n $codec ]] || return 1
  printf '%s %s %s\n' "$codec" "${transfer:-unknown}" "${pix_fmt:-unknown}"
}

cleanup_tmp() {
  if [[ -n $TMP_FILE ]]; then
    rm -f -- "$TMP_FILE"
    TMP_FILE=""
  fi
}

find_sources() {
  local -a depth=(-maxdepth 1)
  if [[ $RECURSIVE -eq 1 ]]; then
    depth=()
  fi
  find "$DIR" "${depth[@]}" -type f ! -name '.*' ! -iname "*$SUFFIX" \
    \( -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.webm' -o -iname '*.mov' \
    -o -iname '*.m4v' -o -iname '*.avi' -o -iname '*.ts' \) -print0 |
    sort -z
}

convert_one() {
  local src=$1 info codec transfer pix_fmt reason out
  if ! info=$(probe "$src"); then
    log "SKIP (probe failed): $src"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return 0
  fi
  read -r codec transfer pix_fmt <<<"$info"
  if ! reason=$(check_stream "$codec" "$transfer" "$pix_fmt"); then
    log "SKIP ($reason): $src"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return 0
  fi

  out="${src%.*}$SUFFIX"
  if [[ -e $out ]]; then
    log "SKIP (output exists): $out"
    COUNT_SKIPPED=$((COUNT_SKIPPED + 1))
    return 0
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    build_encode_cmd "$src" "$out"
    plan "convert $src -> $out ($codec, $transfer, $pix_fmt)"
    plan "run: ${FFMPEG_CMD[*]}"
    plan "verify $out by full decode"
    if [[ $DELETE_ORIGINAL -eq 1 ]]; then
      plan "delete original after verification: $src"
    else
      plan "keep original: $src"
    fi
    COUNT_CONVERTED=$((COUNT_CONVERTED + 1))
    return 0
  fi

  TMP_FILE=$(mktemp -p "$(dirname -- "$src")" --suffix=.mkv .hevc-convert.XXXXXXXX)
  build_encode_cmd "$src" "$TMP_FILE"
  build_verify_cmd "$TMP_FILE"

  log "CONVERTING: $src"
  if ! "${FFMPEG_CMD[@]}"; then
    log "FAILED (encode); original retained: $src"
    cleanup_tmp
    COUNT_FAILED=$((COUNT_FAILED + 1))
    return 0
  fi

  log "VERIFYING: $out"
  if ! "${VERIFY_CMD[@]}"; then
    log "FAILED (verification); original retained: $src"
    cleanup_tmp
    COUNT_FAILED=$((COUNT_FAILED + 1))
    return 0
  fi

  if ! mv -n -- "$TMP_FILE" "$out" || [[ -e $TMP_FILE ]]; then
    log "FAILED (could not finalize $out); original retained: $src"
    cleanup_tmp
    COUNT_FAILED=$((COUNT_FAILED + 1))
    return 0
  fi
  TMP_FILE=""
  COUNT_CONVERTED=$((COUNT_CONVERTED + 1))

  if [[ $DELETE_ORIGINAL -eq 1 ]]; then
    if rm -- "$src"; then
      log "DONE; original deleted: $out"
    else
      log "DONE; could not delete original: $src"
    fi
  else
    log "DONE; original kept: $out"
  fi
}

main() {
  parse_args "$@"

  if [[ $DRY_RUN -eq 0 ]]; then
    command -v ffmpeg >/dev/null || die "ffmpeg not found"
    [[ -e $DEVICE ]] || die "VAAPI device not found: $DEVICE"
  fi
  command -v ffprobe >/dev/null || die "ffprobe not found"
  if [[ -n $DRIVER ]]; then
    export LIBVA_DRIVER_NAME=$DRIVER
  fi

  trap cleanup_tmp EXIT
  trap 'cleanup_tmp; exit 130' INT
  trap 'cleanup_tmp; exit 143' TERM

  local src
  # Read the file list on fd 3 so ffmpeg/ffprobe can never consume it.
  while IFS= read -r -d '' -u 3 src; do
    convert_one "$src" </dev/null
  done 3< <(find_sources)

  local verb=converted
  if [[ $DRY_RUN -eq 1 ]]; then
    verb="to convert"
  fi
  log "summary: $COUNT_CONVERTED $verb, $COUNT_SKIPPED skipped, $COUNT_FAILED failed"
  [[ $COUNT_FAILED -eq 0 ]]
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
