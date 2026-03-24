#!/usr/bin/env bash

set -euo pipefail
shopt -s nullglob

STEP_WITH_BOAT="${STEP_WITH_BOAT:-10}"
STEP_WITHOUT_BOAT="${STEP_WITHOUT_BOAT:-10}"
BACKTRACK_WITH_BOAT="${BACKTRACK_WITH_BOAT:-5}"
MODEL="${MODEL:-LiquidAI/LFM2-VL-450M-GGUF:Q4_0}"
MODEL="LiquidAI/LFM2.5-1.2B-Base-GGUF:Q4_0"
MODEL="LiquidAI/LFM2.5-VL-1.6B-GGUF:Q4_0"
MODEL="unsloth/Qwen3-VL-4B-Instruct-GGUF:Q4_K_M"
CONTEXT="${CONTEXT:-32768}"
TEMP="${TEMP:-0.1}"
ENABLE_FFMPEG_ENHANCE="${ENABLE_FFMPEG_ENHANCE:-1}"
DETECT_PROMPT="Is there a long narrow red boat on the water? Reply only: boat: yes or boat: no."
OCR_PROMPT="Read the visible number on the red boat. Reply only: boat number: {number}. If no clear number is visible, reply only: boat number: none."
OUT_ROOT="${OUT_ROOT:-canoe_scan}"
FORCE_EXTRACT="${FORCE_EXTRACT:-0}"
VIDEO_GLOB="${VIDEO_GLOB:-*.mjpeg.mkv}"

run_prompt() {
  local image="$1"
  local prompt="$2"

  printf '/image %s\n%s\n/quit\n' "$image" "$prompt" | \
    llama-mtmd-cli \
      -hf "$MODEL" \
      -c "$CONTEXT" \
      --temp "$TEMP" 2>&1
}

usage() {
  cat <<'EOF'
Usage: ./scan_canoe_numbers.sh [filename-contains]

Scans all ./*.mjpeg.mkv files in the current directory.

Outputs:
  canoe_scan/<video-name>/frames/*.jpg
  canoe_scan/<video-name>/results.tsv
  canoe_scan/<video-name>/llama.log
  canoe_scan/summary_analyzed_frames.tsv

Environment overrides:
  MODEL=...
  CONTEXT=32768
  TEMP=0.1
  STEP_WITH_BOAT=10
  STEP_WITHOUT_BOAT=10
  BACKTRACK_WITH_BOAT=5
  ENABLE_FFMPEG_ENHANCE=1
  DETECT_PROMPT='...'
  OCR_PROMPT='...'
  OUT_ROOT=...
  FORCE_EXTRACT=1   # re-extract frames even if JPGs already exist
  VIDEO_GLOB='test_120fps_1.mjpeg.mkv'
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if (( $# > 1 )); then
  usage >&2
  exit 1
fi

FILENAME_FILTER="${1:-}"

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf 'Missing required command: %s\n' "$cmd" >&2
    exit 1
  fi
}

require_cmd ffmpeg
require_cmd llama-mtmd-cli
require_cmd grep
require_cmd sed

parse_detect_result() {
  local raw_output="$1"
  local result

  result="$(printf '%s\n' "$raw_output" | grep -Eo 'boat: (yes|no)' | tail -n 1 || true)"
  if [[ -z "$result" ]]; then
    result="NO_MATCH"
  fi

  printf '%s\n' "$result"
}

parse_ocr_result() {
  local raw_output="$1"
  local result

  result="$(printf '%s\n' "$raw_output" | grep -Eo 'boat number: (none|[0-9]+)' | tail -n 1 || true)"
  if [[ -z "$result" ]]; then
    result="NO_MATCH"
  fi

  printf '%s\n' "$result"
}

enhance_with_ffmpeg() {
  local input="$1"
  local output="$2"

  ffmpeg \
    -hide_banner \
    -loglevel error \
    -y \
    -i "$input" \
    -vf "scale=iw*2:ih*2:flags=lanczos,hqdn3d=1.5:1.5:6:6,unsharp=5:5:1.0:5:5:0.0" \
    "$output"
}

result_token() {
  local result="$1"

  if [[ "$result" =~ ^boat\ number:\ ([0-9]+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  elif [[ "$result" == "boat number: none" ]]; then
    printf 'none\n'
  elif [[ "$result" == "SKIPPED" ]]; then
    printf 'skipped\n'
  else
    printf 'unknown\n'
  fi
}

resolve_final_result() {
  local original_result="$1"
  local ffmpeg_result="$2"
  local original_token
  local ffmpeg_token

  original_token="$(result_token "$original_result")"
  ffmpeg_token="$(result_token "$ffmpeg_result")"

  if [[ "$original_token" =~ ^[0-9]+$ ]] && [[ "$original_token" == "$ffmpeg_token" ]]; then
    printf 'boat number: %s\tconsensus\n' "$original_token"
    return 0
  fi

  if [[ "$original_token" =~ ^[0-9]+$ ]] && [[ ! "$ffmpeg_token" =~ ^[0-9]+$ ]]; then
    printf 'boat number: %s\toriginal-only\n' "$original_token"
    return 0
  fi

  if [[ "$original_token" == "none" ]] || [[ "$ffmpeg_token" == "none" ]]; then
    printf 'boat number: none\tno-number\n'
    return 0
  fi

  printf 'NO_MATCH\tno-consensus\n'
}

videos=( ./$VIDEO_GLOB )
if (( ${#videos[@]} == 0 )); then
  printf 'No videos matching %s found in %s\n' "$VIDEO_GLOB" "$PWD" >&2
  exit 1
fi

filtered_videos=()
filtered_video_count=0
for video in "${videos[@]}"; do
  video_name="$(basename "$video")"
  if [[ -z "$FILENAME_FILTER" || "$video_name" == *"$FILENAME_FILTER"* ]]; then
    filtered_videos+=( "$video" )
    ((filtered_video_count += 1))
  fi
done

if (( filtered_video_count == 0 )); then
  if [[ -n "$FILENAME_FILTER" ]]; then
    printf 'No videos matching %s with filename containing %s found in %s\n' "$VIDEO_GLOB" "$FILENAME_FILTER" "$PWD" >&2
  else
    printf 'No videos matching %s found in %s\n' "$VIDEO_GLOB" "$PWD" >&2
  fi
  exit 1
fi
videos=( "${filtered_videos[@]}" )

mkdir -p "$OUT_ROOT"

overall_start_ts="$(date +%s)"
summary_file="$OUT_ROOT/summary_analyzed_frames.tsv"
summary_rows_tmp="$(mktemp)"
summary_tmp="$(mktemp)"
trap 'rm -f "$summary_rows_tmp" "$summary_tmp"' EXIT

printf 'video\timage\tboat\tnumber\n' > "$summary_rows_tmp"

for video in "${videos[@]}"; do
  video_name="$(basename "$video")"
  video_base="${video_name%.mjpeg.mkv}"
  if [[ "$video_base" == "$video_name" ]]; then
    video_base="${video_name%.*}"
  fi

  video_dir="$OUT_ROOT/$video_base"
  frames_dir="$video_dir/frames"
  enhanced_dir="$video_dir/enhanced"
  results_file="$video_dir/results.tsv"
  log_file="$video_dir/llama.log"
  extract_ok_file="$video_dir/.extract-ok"

  mkdir -p "$frames_dir"
  mkdir -p "$enhanced_dir"

  if [[ "$FORCE_EXTRACT" == "1" ]]; then
    find "$frames_dir" -maxdepth 1 -type f -name '*.jpg' -delete
    rm -f "$extract_ok_file"
  fi

  if [[ -f "$extract_ok_file" ]] && compgen -G "$frames_dir/*.jpg" >/dev/null; then
    printf 'Using existing frames for %s\n' "$video_name"
  else
    printf 'Extracting frames from %s\n' "$video_name"
    find "$frames_dir" -maxdepth 1 -type f -name '*.jpg' -delete
    ffmpeg \
      -hide_banner \
      -loglevel error \
      -y \
      -fflags +genpts \
      -i "$video" \
      "$frames_dir/frame_%06d.jpg"
    : > "$extract_ok_file"
  fi

  : > "$results_file"
  : > "$log_file"
  printf 'image\tdetect_result\tdetect_exit_code\tocr_original_result\tocr_original_exit_code\tocr_ffmpeg_result\tocr_ffmpeg_exit_code\tfinal_result\tfinal_source\n' >> "$results_file"

  frames=( "$frames_dir"/*.jpg )
  frame_total=${#frames[@]}
  sample_idx=0
  current_step=$STEP_WITHOUT_BOAT
  processed_indices=()

  while (( sample_idx < frame_total )); do
    if [[ -n "${processed_indices[$sample_idx]:-}" ]]; then
      sample_idx=$((sample_idx + current_step))
      continue
    fi

    img="${frames[$sample_idx]}"
    frame_number=$((sample_idx + 1))
    img_name="$(basename "$img")"

    printf '[%s] frame %d: %s\n' "$video_name" "$frame_number" "$img_name"

    set +e
    detect_raw_output="$(run_prompt "$img" "$DETECT_PROMPT")"
    detect_rc=$?
    set -e

    processed_indices[$sample_idx]=1

    detect_result="$(parse_detect_result "$detect_raw_output")"
    ocr_original_result="SKIPPED"
    ocr_original_rc="-"
    ocr_ffmpeg_result="SKIPPED"
    ocr_ffmpeg_rc="-"
    final_result="NO_MATCH"
    final_source="not-run"
    ocr_raw_output=""
    ocr_ffmpeg_raw_output=""
    next_step=$STEP_WITHOUT_BOAT
    next_idx=$((sample_idx + STEP_WITHOUT_BOAT))

    if [[ "$detect_result" == "boat: no" ]]; then
      final_result="boat number: none"
      final_source="detect-no"
    elif [[ "$detect_result" == "boat: yes" ]]; then
      set +e
      ocr_raw_output="$(run_prompt "$img" "$OCR_PROMPT")"
      ocr_original_rc=$?
      set -e

      ocr_original_result="$(parse_ocr_result "$ocr_raw_output")"

      img_stem="${img_name%.*}"

      if [[ "$ENABLE_FFMPEG_ENHANCE" != "0" ]]; then
        ffmpeg_variant="$enhanced_dir/${img_stem}.ffmpeg.png"
        set +e
        enhance_with_ffmpeg "$img" "$ffmpeg_variant" >/dev/null 2>&1
        ffmpeg_enhance_rc=$?
        set -e

        if (( ffmpeg_enhance_rc == 0 )); then
          set +e
          ocr_ffmpeg_raw_output="$(run_prompt "$ffmpeg_variant" "$OCR_PROMPT")"
          ocr_ffmpeg_rc=$?
          set -e
          ocr_ffmpeg_result="$(parse_ocr_result "$ocr_ffmpeg_raw_output")"
        else
          ocr_ffmpeg_rc=$ffmpeg_enhance_rc
          ocr_ffmpeg_result="NO_MATCH"
          ocr_ffmpeg_raw_output="enhancement failed"
        fi
      fi

      resolved_final="$(resolve_final_result "$ocr_original_result" "$ocr_ffmpeg_result")"
      final_result="${resolved_final%%$'\t'*}"
      final_source="${resolved_final#*$'\t'}"
      next_step=$STEP_WITH_BOAT

      if (( current_step == STEP_WITHOUT_BOAT )); then
        next_idx=$((sample_idx - BACKTRACK_WITH_BOAT))
        if (( next_idx < 0 )); then
          next_idx=0
        fi
      else
        next_idx=$((sample_idx + STEP_WITH_BOAT))
      fi
    elif [[ "$detect_result" == "NO_MATCH" ]]; then
      next_step=$STEP_WITH_BOAT
      next_idx=$((sample_idx + STEP_WITH_BOAT))
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$img_name" \
      "$detect_result" \
      "$detect_rc" \
      "$ocr_original_result" \
      "$ocr_original_rc" \
      "$ocr_ffmpeg_result" \
      "$ocr_ffmpeg_rc" \
      "$final_result" \
      "$final_source" >> "$results_file"

    {
      printf '=== %s ===\n' "$img_name"
      printf '[detect] exit_code: %s\n' "$detect_rc"
      printf '%s\n' "$detect_raw_output"
      printf '\n'
      printf '[ocr-original] exit_code: %s\n' "$ocr_original_rc"
      if [[ "$ocr_original_result" == "SKIPPED" ]]; then
        printf 'SKIPPED\n'
      else
        printf '%s\n' "$ocr_raw_output"
      fi
      printf '\n'
      printf '[ocr-ffmpeg] exit_code: %s\n' "$ocr_ffmpeg_rc"
      if [[ "$ocr_ffmpeg_result" == "SKIPPED" ]]; then
        printf 'SKIPPED\n'
      else
        printf '%s\n' "$ocr_ffmpeg_raw_output"
      fi
      printf '\n'
      printf '[final] source: %s\n' "$final_source"
      printf '[final] result: %s\n' "$final_result"
      printf '\n'
    } >> "$log_file"

    summary_boat="unknown"
    summary_number="unknown"

    if [[ "$detect_result" =~ ^boat:\ (yes|no)$ ]]; then
      summary_boat="${BASH_REMATCH[1]}"
    elif [[ "$detect_result" == "NO_MATCH" ]]; then
      summary_boat="unknown"
    fi

    if [[ "$final_result" =~ ^boat\ number:\ ([0-9]+)$ ]]; then
      summary_number="${BASH_REMATCH[1]}"
    elif [[ "$final_result" == "boat number: none" ]]; then
      summary_number="none"
    elif [[ "$final_result" == "NO_MATCH" ]]; then
      summary_number="unknown"
    fi

    printf '%s\t%s\t%s\t%s\n' \
      "$video_name" \
      "$img_name" \
      "$summary_boat" \
      "$summary_number" >> "$summary_rows_tmp"
    current_step=$next_step
    sample_idx=$next_idx
  done

  if (( frame_total == 0 )); then
    printf '[%s] no JPG frames were extracted\n' "$video_name" >&2
  fi

done

overall_end_ts="$(date +%s)"
overall_elapsed_seconds=$((overall_end_ts - overall_start_ts))
overall_elapsed_hms="$(printf '%02d:%02d:%02d' \
  $((overall_elapsed_seconds / 3600)) \
  $(((overall_elapsed_seconds % 3600) / 60)) \
  $((overall_elapsed_seconds % 60)))"

{
  printf '# model\t%s\n' "$MODEL"
  printf '# execution_time_seconds\t%s\n' "$overall_elapsed_seconds"
  printf '# execution_time_hms\t%s\n' "$overall_elapsed_hms"
  cat "$summary_rows_tmp"
} > "$summary_tmp"

mv "$summary_tmp" "$summary_file"
trap - EXIT

printf '\nSummary written to %s\n' "$summary_file"
cat "$summary_file"
