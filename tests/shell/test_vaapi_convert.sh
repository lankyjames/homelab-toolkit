#!/usr/bin/env bash
# Tests for plex/convert/vaapi-hevc-convert.sh (run via tests/run.sh).
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"

SCRIPT="$REPO_ROOT/plex/convert/vaapi-hevc-convert.sh"

# make_video NAME CODEC TRANSFER PIX_FMT: fake video plus probe data for the
# ffprobe stub.
make_video() {
  local path="$VIDEOS/$1"
  mkdir -p "$(dirname -- "$path")"
  echo "source $1" >"$path"
  printf 'codec_name=%s\ncolor_transfer=%s\npix_fmt=%s\n' "$2" "$3" "$4" >"$path.probe"
}

setup_videos() {
  VIDEOS="$TMP/videos"
  DEVICE="$TMP/renderD128"
  mkdir -p "$VIDEOS"
  touch "$DEVICE"
}

convert() {
  run bash "$SCRIPT" --dir "$VIDEOS" --device "$DEVICE" "$@"
}

test_help() {
  run bash "$SCRIPT" --help
  assert_eq "$RC" 0
  assert_contains "$OUT" "--dry-run"
  assert_contains "$OUT" "--delete-original"
}

test_unknown_option_fails() {
  run bash "$SCRIPT" --frobnicate
  assert_eq "$RC" 1
  assert_contains "$OUT" "unknown option"
}

test_invalid_qp_fails() {
  setup_videos
  convert --qp 99 --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "--qp must be"
  convert --qp abc --dry-run
  assert_eq "$RC" 1
}

test_invalid_codecs_fails() {
  setup_videos
  convert --codecs 'av1;rm' --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "--codecs must be"
}

test_missing_directory_fails() {
  run bash "$SCRIPT" --dir "$TMP/nope" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "directory not found"
}

test_dry_run_plan_and_skip_rules() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  make_video "Clip B.mkv" h264 bt709 yuv420p
  make_video "Clip C.mkv" av1 smpte2084 yuv420p10le
  make_video "Clip D.mkv" av1 bt709 yuv420p10le
  make_video "Clip E.mp4" av1 bt709 yuv420p
  make_video "Clip F.mkv" av1 bt709 yuv420p
  echo 'done' >"$VIDEOS/Clip F.hevc.mkv"
  make_video "Clip G.hevc.mkv" hevc bt709 yuv420p
  echo notes >"$VIDEOS/notes.txt"

  convert --dry-run
  assert_eq "$RC" 0
  assert_contains "$OUT" "PLAN: convert $VIDEOS/Clip A.mkv -> $VIDEOS/Clip A.hevc.mkv (av1, bt709, yuv420p)"
  assert_contains "$OUT" "SKIP (codec h264 not selected): $VIDEOS/Clip B.mkv"
  assert_contains "$OUT" "SKIP (HDR or unconfirmed SDR (color_transfer=smpte2084)): $VIDEOS/Clip C.mkv"
  assert_contains "$OUT" "SKIP (high bit depth (pix_fmt=yuv420p10le)): $VIDEOS/Clip D.mkv"
  assert_contains "$OUT" "SKIP (output exists): $VIDEOS/Clip F.hevc.mkv"
  assert_not_contains "$OUT" "Clip G"
  assert_not_contains "$OUT" "notes.txt"
  assert_contains "$OUT" "keep original: $VIDEOS/Clip A.mkv"
  assert_contains "$OUT" "summary: 2 to convert, 4 skipped, 0 failed"
  # MP4 text subtitles are converted, Matroska subtitles copied.
  assert_contains "$(grep -A1 'Clip E.mp4 ->' <<<"$OUT")" "-c:s srt"
  assert_contains "$(grep -A1 'Clip A.mkv ->' <<<"$OUT")" "-c:s copy"
  # Dry run never runs ffmpeg and changes nothing.
  assert_not_contains "$(cat "$STUB_LOG")" "ffmpeg "
  assert_no_file "$VIDEOS/Clip A.hevc.mkv"
}

test_dry_run_encode_options() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  convert --dry-run --qp 30 --audio-bitrate 160k --delete-original
  assert_eq "$RC" 0
  assert_contains "$OUT" "-vaapi_device $DEVICE"
  assert_contains "$OUT" "-vf format=nv12,hwupload"
  assert_contains "$OUT" "-c:v hevc_vaapi -rc_mode CQP -qp 30"
  assert_contains "$OUT" "-b:a 160k"
  assert_contains "$OUT" "-map 0:v:0 -map 0:a? -map 0:s? -map 0:t?"
  assert_contains "$OUT" "delete original after verification: $VIDEOS/Clip A.mkv"
}

test_dry_run_hw_decode() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  convert --dry-run --hw-decode
  assert_eq "$RC" 0
  assert_contains "$OUT" "-hwaccel vaapi -hwaccel_device $DEVICE -hwaccel_output_format vaapi"
  assert_not_contains "$OUT" "hwupload"
}

test_codec_list_selects_vp9() {
  setup_videos
  make_video "Clip V.webm" vp9 bt709 yuv420p
  convert --dry-run
  assert_contains "$OUT" "codec vp9 not selected"
  convert --dry-run --codecs av1,vp9
  assert_contains "$OUT" "PLAN: convert $VIDEOS/Clip V.webm -> $VIDEOS/Clip V.hevc.mkv"
}

test_recursive_flag() {
  setup_videos
  make_video "sub/Clip S.mkv" av1 bt709 yuv420p
  convert --dry-run
  assert_contains "$OUT" "summary: 0 to convert"
  convert --dry-run --recursive
  assert_contains "$OUT" "PLAN: convert $VIDEOS/sub/Clip S.mkv"
}

test_convert_keeps_original_by_default() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  convert
  assert_eq "$RC" 0
  assert_file "$VIDEOS/Clip A.hevc.mkv"
  assert_file "$VIDEOS/Clip A.mkv"
  assert_contains "$OUT" "DONE; original kept"
  assert_eq "$(find "$VIDEOS" -name '.hevc-convert.*' | wc -l)" 0
  assert_eq "$(grep -c '^ffmpeg ' "$STUB_LOG")" 2
  assert_contains "$(sed -n 1p <(grep '^ffmpeg ' "$STUB_LOG"))" "-c:v hevc_vaapi"
  assert_contains "$(sed -n 2p <(grep '^ffmpeg ' "$STUB_LOG"))" "-xerror"
}

test_convert_delete_original() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  convert --delete-original
  assert_eq "$RC" 0
  assert_file "$VIDEOS/Clip A.hevc.mkv"
  assert_no_file "$VIDEOS/Clip A.mkv"
}

test_verification_failure_keeps_original() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  FAKE_FFMPEG_VERIFY_RC=1 convert --delete-original
  assert_eq "$RC" 1
  assert_contains "$OUT" "FAILED (verification); original retained"
  assert_file "$VIDEOS/Clip A.mkv"
  assert_no_file "$VIDEOS/Clip A.hevc.mkv"
  assert_eq "$(find "$VIDEOS" -name '.hevc-convert.*' | wc -l)" 0
}

test_encode_failure_keeps_original() {
  setup_videos
  make_video "Clip A.mkv" av1 bt709 yuv420p
  FAKE_FFMPEG_ENCODE_RC=1 convert --delete-original
  assert_eq "$RC" 1
  assert_contains "$OUT" "FAILED (encode)"
  assert_contains "$OUT" "summary: 0 converted, 0 skipped, 1 failed"
  assert_file "$VIDEOS/Clip A.mkv"
  assert_eq "$(find "$VIDEOS" -name '.hevc-convert.*' | wc -l)" 0
}

test_missing_device_fails_without_dry_run() {
  setup_videos
  run bash "$SCRIPT" --dir "$VIDEOS" --device "$TMP/missing"
  assert_eq "$RC" 1
  assert_contains "$OUT" "VAAPI device not found"
}

run_tests
[[ $TESTS_FAILED -eq 0 ]]
