# script

```bash
#!/usr/bin/env bash

set -euo pipefail
shopt -s nullglob

STEP_WITH_BOAT="${STEP_WITH_BOAT:-10}"
STEP_WITHOUT_BOAT="${STEP_WITHOUT_BOAT:-100}"
BACKTRACK_WITH_BOAT="${BACKTRACK_WITH_BOAT:-50}"
MODEL="${MODEL:-LiquidAI/LFM2-VL-450M-GGUF:Q4_0}"
MODEL="LiquidAI/LFM2.5-1.2B-Base-GGUF:Q4_0"
MODEL="LiquidAI/LFM2.5-VL-1.6B-GGUF:Q4_0"
MODEL="unsloth/Qwen3-VL-4B-Instruct-GGUF:Q4_K_M"
CONTEXT="${CONTEXT:-32768}"
TEMP="${TEMP:-0.1}"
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
Usage: ./scan_canoe_numbers.sh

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
  STEP_WITHOUT_BOAT=100
  BACKTRACK_WITH_BOAT=50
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

videos=( ./$VIDEO_GLOB )
if (( ${#videos[@]} == 0 )); then
  printf 'No videos matching %s found in %s\n' "$VIDEO_GLOB" "$PWD" >&2
  exit 1
fi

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
  results_file="$video_dir/results.tsv"
  log_file="$video_dir/llama.log"
  extract_ok_file="$video_dir/.extract-ok"

  mkdir -p "$frames_dir"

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
  printf 'image\tdetect_result\tdetect_exit_code\tocr_result\tocr_exit_code\tfinal_result\n' >> "$results_file"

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
    ocr_result="SKIPPED"
    ocr_rc="-"
    final_result="NO_MATCH"
    ocr_raw_output=""
    next_step=$STEP_WITHOUT_BOAT
    next_idx=$((sample_idx + STEP_WITHOUT_BOAT))

    if [[ "$detect_result" == "boat: no" ]]; then
      final_result="boat number: none"
    elif [[ "$detect_result" == "boat: yes" ]]; then
      set +e
      ocr_raw_output="$(run_prompt "$img" "$OCR_PROMPT")"
      ocr_rc=$?
      set -e

      ocr_result="$(parse_ocr_result "$ocr_raw_output")"
      final_result="$ocr_result"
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

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$img_name" \
      "$detect_result" \
      "$detect_rc" \
      "$ocr_result" \
      "$ocr_rc" \
      "$final_result" >> "$results_file"

    {
      printf '=== %s ===\n' "$img_name"
      printf '[detect] exit_code: %s\n' "$detect_rc"
      printf '%s\n' "$detect_raw_output"
      printf '\n'
      printf '[ocr] exit_code: %s\n' "$ocr_rc"
      if [[ "$ocr_result" == "SKIPPED" ]]; then
        printf 'SKIPPED\n'
      else
        printf '%s\n' "$ocr_raw_output"
      fi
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
```

# result

```bash
Summary written to canoe_scan/summary_analyzed_frames.tsv
# model	unsloth/Qwen3-VL-4B-Instruct-GGUF:Q4_K_M
# execution_time_seconds	24770
# execution_time_hms	06:52:50
video	image	boat	number
test_120fps_1.mjpeg.mkv	frame_000001.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000101.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000201.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000301.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000401.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000501.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000601.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000701.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000801.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_000901.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001001.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001101.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001201.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001301.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001401.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001501.jpg	no	none
test_120fps_1.mjpeg.mkv	frame_001601.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001551.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001561.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001571.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001581.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001591.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001611.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001621.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001631.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001641.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001651.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001661.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001671.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001681.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001691.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001701.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001711.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001721.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001731.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001741.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001751.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001761.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001771.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001781.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001791.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001801.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001811.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001821.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001831.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001841.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001851.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001861.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001871.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001881.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001891.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001901.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001911.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001921.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001931.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001941.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001951.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001961.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001971.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001981.jpg	yes	none
test_120fps_1.mjpeg.mkv	frame_001991.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000001.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000101.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000201.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000301.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000401.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000501.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000601.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000701.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000801.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000751.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000851.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000811.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000821.jpg	no	none
test_120fps_2.mjpeg.mkv	frame_000921.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000871.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000881.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000891.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000901.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000911.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000931.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000941.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000951.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000961.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000971.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000981.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_000991.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001001.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001011.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001021.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001031.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001041.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001051.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001061.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001071.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001081.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001091.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001101.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001111.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001121.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001131.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001141.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001151.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001161.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001171.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001181.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001191.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001201.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001211.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001221.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001231.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001241.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001251.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001261.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001271.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001281.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001291.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001301.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001311.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001321.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001331.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001341.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001351.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001361.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001371.jpg	yes	none
test_120fps_2.mjpeg.mkv	frame_001381.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000001.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000101.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000201.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000301.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000401.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000501.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000601.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000701.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000651.jpg	no	none
test_120fps_st1.mjpeg.mkv	frame_000751.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000711.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000721.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000731.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000741.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000761.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000771.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000781.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000791.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000801.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000811.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000821.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000831.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000841.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000851.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000861.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000871.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000881.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000891.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000901.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000911.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000921.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000931.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000941.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000951.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000961.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000971.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000981.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_000991.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001001.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001011.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001021.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001031.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001041.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001051.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001061.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001071.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001081.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001091.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001101.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001111.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001121.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001131.jpg	yes	none
test_120fps_st1.mjpeg.mkv	frame_001141.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000001.jpg	no	none
test_120fps_st2.mjpeg.mkv	frame_000101.jpg	no	none
test_120fps_st2.mjpeg.mkv	frame_000201.jpg	no	none
test_120fps_st2.mjpeg.mkv	frame_000301.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000251.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000261.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000271.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000281.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000291.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000311.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000321.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000331.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000341.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000351.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000361.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000371.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000381.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000391.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000401.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000411.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000421.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000431.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000441.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000451.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000461.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000471.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000481.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000491.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000501.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000511.jpg	yes	1
test_120fps_st2.mjpeg.mkv	frame_000521.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000531.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000541.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000551.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000561.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000571.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000581.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000591.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000601.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000611.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000621.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000631.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000641.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000651.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000661.jpg	yes	none
test_120fps_st2.mjpeg.mkv	frame_000671.jpg	no	none
test_120fps_st3.mjpeg.mkv	frame_000001.jpg	no	none
test_120fps_st3.mjpeg.mkv	frame_000101.jpg	no	none
test_120fps_st3.mjpeg.mkv	frame_000201.jpg	no	none
test_120fps_st3.mjpeg.mkv	frame_000301.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000251.jpg	no	none
test_120fps_st3.mjpeg.mkv	frame_000351.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000311.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000321.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000331.jpg	yes	1
test_120fps_st3.mjpeg.mkv	frame_000341.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000361.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000371.jpg	yes	1
test_120fps_st3.mjpeg.mkv	frame_000381.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000391.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000401.jpg	yes	12
test_120fps_st3.mjpeg.mkv	frame_000411.jpg	yes	1
test_120fps_st3.mjpeg.mkv	frame_000421.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000431.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000441.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000451.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000461.jpg	yes	1
test_120fps_st3.mjpeg.mkv	frame_000471.jpg	yes	1
test_120fps_st3.mjpeg.mkv	frame_000481.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000491.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000501.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000511.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000521.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000531.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000541.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000551.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000561.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000571.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000581.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000591.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000601.jpg	yes	none
test_120fps_st3.mjpeg.mkv	frame_000611.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000001.jpg	no	none
test_120fps_st4.mjpeg.mkv	frame_000101.jpg	no	none
test_120fps_st4.mjpeg.mkv	frame_000201.jpg	no	none
test_120fps_st4.mjpeg.mkv	frame_000301.jpg	no	none
test_120fps_st4.mjpeg.mkv	frame_000401.jpg	no	none
test_120fps_st4.mjpeg.mkv	frame_000501.jpg	no	none
test_120fps_st4.mjpeg.mkv	frame_000601.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000551.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000561.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000571.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000581.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000591.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000611.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000621.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000631.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000641.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000651.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000661.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000671.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000681.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000691.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000701.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000711.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000721.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000731.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000741.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000751.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000761.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000771.jpg	yes	11
test_120fps_st4.mjpeg.mkv	frame_000781.jpg	yes	1
test_120fps_st4.mjpeg.mkv	frame_000791.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000801.jpg	yes	none
test_120fps_st4.mjpeg.mkv	frame_000811.jpg	yes	none
test_34.9.mjpeg.mkv	frame_000001.jpg	no	none
test_34.9.mjpeg.mkv	frame_000101.jpg	no	none
test_34.9.mjpeg.mkv	frame_000201.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000151.jpg	no	none
test_34.9.mjpeg.mkv	frame_000251.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000211.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000221.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000231.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000241.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000261.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000271.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000281.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000291.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000301.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000311.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000321.jpg	yes	9
test_34.9.mjpeg.mkv	frame_000331.jpg	yes	none
test_34.9.mjpeg.mkv	frame_000341.jpg	yes	none
test_34.9.mjpeg.mkv	frame_000351.jpg	yes	none
test_34.9.mjpeg.mkv	frame_000361.jpg	yes	none
test_34.9.mjpeg.mkv	frame_000371.jpg	yes	none
test_36.9.mjpeg.mkv	frame_000001.jpg	no	none
test_36.9.mjpeg.mkv	frame_000101.jpg	no	none
test_36.9.mjpeg.mkv	frame_000201.jpg	no	none
test_36.9.mjpeg.mkv	frame_000301.jpg	no	none
test_37.mjpeg.mkv	frame_000001.jpg	no	none
test_37.mjpeg.mkv	frame_000101.jpg	no	none
test_38.mjpeg.mkv	frame_000001.jpg	no	none
test_38.mjpeg.mkv	frame_000101.jpg	no	none
test_38.mjpeg.mkv	frame_000201.jpg	no	none
test_38.mjpeg.mkv	frame_000301.jpg	yes	none
test_38.mjpeg.mkv	frame_000251.jpg	no	none
test_38.mjpeg.mkv	frame_000351.jpg	yes	none
test_38.mjpeg.mkv	frame_000311.jpg	yes	none
test_38.mjpeg.mkv	frame_000321.jpg	yes	none
test_38.mjpeg.mkv	frame_000331.jpg	yes	none
test_38.mjpeg.mkv	frame_000341.jpg	yes	none
test_38.mjpeg.mkv	frame_000361.jpg	yes	none
test_38.mjpeg.mkv	frame_000371.jpg	no	none
test_39.278.mjpeg.mkv	frame_000001.jpg	no	none
test_39.278.mjpeg.mkv	frame_000101.jpg	no	none
test_39.278.mjpeg.mkv	frame_000201.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000151.jpg	no	none
test_39.278.mjpeg.mkv	frame_000251.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000211.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000221.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000231.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000241.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000261.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000271.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000281.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000291.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000301.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000311.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000321.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000331.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000341.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000351.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000361.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000371.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000381.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000391.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000401.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000411.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000421.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000431.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000441.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000451.jpg	yes	278
test_39.278.mjpeg.mkv	frame_000461.jpg	yes	273
test_39.278.mjpeg.mkv	frame_000471.jpg	yes	none
test_39.278.mjpeg.mkv	frame_000481.jpg	yes	none
test_39.278.mjpeg.mkv	frame_000491.jpg	yes	none
test_40.mjpeg.mkv	frame_000001.jpg	no	none
test_40.mjpeg.mkv	frame_000101.jpg	no	none
test_40.mjpeg.mkv	frame_000201.jpg	yes	none
test_40.mjpeg.mkv	frame_000151.jpg	yes	none
test_40.mjpeg.mkv	frame_000161.jpg	yes	none
test_40.mjpeg.mkv	frame_000171.jpg	yes	none
test_40.mjpeg.mkv	frame_000181.jpg	yes	none
test_40.mjpeg.mkv	frame_000191.jpg	yes	none
test_40.mjpeg.mkv	frame_000211.jpg	yes	none
test_40.mjpeg.mkv	frame_000221.jpg	yes	none
test_40.mjpeg.mkv	frame_000231.jpg	yes	none
test_40.mjpeg.mkv	frame_000241.jpg	yes	none
test_41.mjpeg.mkv	frame_000001.jpg	no	none
test_41.mjpeg.mkv	frame_000101.jpg	no	none
test_41.mjpeg.mkv	frame_000201.jpg	yes	none
test_41.mjpeg.mkv	frame_000151.jpg	yes	none
test_41.mjpeg.mkv	frame_000161.jpg	yes	none
test_41.mjpeg.mkv	frame_000171.jpg	yes	none
test_41.mjpeg.mkv	frame_000181.jpg	yes	none
test_41.mjpeg.mkv	frame_000191.jpg	yes	none
test_41.mjpeg.mkv	frame_000211.jpg	yes	none
test_41.mjpeg.mkv	frame_000221.jpg	no	none
# raw video files
test_10.mjpeg.mkv	frame_000001.jpg	no	none
test_10.mjpeg.mkv	frame_000021.jpg	no	none
test_10.mjpeg.mkv	frame_000041.jpg	no	none
test_10.mjpeg.mkv	frame_000061.jpg	no	none
test_10.mjpeg.mkv	frame_000081.jpg	no	none
test_10.mjpeg.mkv	frame_000101.jpg	yes	none
test_10.mjpeg.mkv	frame_000091.jpg	yes	none
test_10.mjpeg.mkv	frame_000096.jpg	yes	none
test_10.mjpeg.mkv	frame_000106.jpg	yes	none
test_10.mjpeg.mkv	frame_000111.jpg	yes	none
test_10.mjpeg.mkv	frame_000116.jpg	yes	none
test_10.mjpeg.mkv	frame_000121.jpg	yes	none
test_11.mjpeg.mkv	frame_000001.jpg	no	none
test_11.mjpeg.mkv	frame_000021.jpg	no	none
test_11.mjpeg.mkv	frame_000041.jpg	yes	none
test_11.mjpeg.mkv	frame_000031.jpg	no	none
test_11.mjpeg.mkv	frame_000051.jpg	yes	none
test_11.mjpeg.mkv	frame_000046.jpg	yes	none
test_11.mjpeg.mkv	frame_000056.jpg	yes	none
test_11.mjpeg.mkv	frame_000061.jpg	yes	none
test_11.mjpeg.mkv	frame_000066.jpg	yes	none
test_11.mjpeg.mkv	frame_000071.jpg	yes	none
test_11.mjpeg.mkv	frame_000076.jpg	yes	none
test_11.mjpeg.mkv	frame_000081.jpg	yes	none
test_12.mjpeg.mkv	frame_000001.jpg	no	none
test_12.mjpeg.mkv	frame_000021.jpg	no	none
test_12.mjpeg.mkv	frame_000041.jpg	no	none
test_13.mjpeg.mkv	frame_000001.jpg	no	none
test_13.mjpeg.mkv	frame_000021.jpg	no	none
test_25.mjpeg.mkv	frame_000001.jpg	no	none
test_26.mjpeg.mkv	frame_000001.jpg	no	none
test_26.mjpeg.mkv	frame_000021.jpg	yes	none
test_26.mjpeg.mkv	frame_000011.jpg	no	none
test_27.mjpeg.mkv	frame_000001.jpg	no	none
test_27.mjpeg.mkv	frame_000021.jpg	no	none
test_27.mjpeg.mkv	frame_000041.jpg	no	none
test_27.mjpeg.mkv	frame_000061.jpg	no	none
test_27.mjpeg.mkv	frame_000081.jpg	no	none
test_27.mjpeg.mkv	frame_000101.jpg	yes	none
test_27.mjpeg.mkv	frame_000091.jpg	yes	none
test_27.mjpeg.mkv	frame_000096.jpg	yes	none
test_27.mjpeg.mkv	frame_000106.jpg	yes	none
test_27.mjpeg.mkv	frame_000111.jpg	yes	none
test_27.mjpeg.mkv	frame_000116.jpg	yes	none
test_27.mjpeg.mkv	frame_000121.jpg	yes	none
test_27.mjpeg.mkv	frame_000126.jpg	yes	none
test_27.mjpeg.mkv	frame_000131.jpg	yes	none
test_27.mjpeg.mkv	frame_000136.jpg	yes	none
test_27.mjpeg.mkv	frame_000141.jpg	yes	none
test_27.mjpeg.mkv	frame_000146.jpg	yes	none
test_27.mjpeg.mkv	frame_000151.jpg	yes	none
test_27.mjpeg.mkv	frame_000156.jpg	yes	none
test_27.mjpeg.mkv	frame_000161.jpg	yes	none
test_27.mjpeg.mkv	frame_000166.jpg	yes	none
test_28.mjpeg.mkv	frame_000001.jpg	no	none
test_28.mjpeg.mkv	frame_000021.jpg	no	none
test_28.mjpeg.mkv	frame_000041.jpg	no	none
test_28.mjpeg.mkv	frame_000061.jpg	no	none
test_28.mjpeg.mkv	frame_000081.jpg	no	none
test_28.mjpeg.mkv	frame_000101.jpg	yes	none
test_28.mjpeg.mkv	frame_000091.jpg	no	none
test_28.mjpeg.mkv	frame_000111.jpg	yes	none
test_28.mjpeg.mkv	frame_000106.jpg	yes	none
test_28.mjpeg.mkv	frame_000116.jpg	yes	none
test_28.mjpeg.mkv	frame_000121.jpg	yes	none
test_28.mjpeg.mkv	frame_000126.jpg	yes	none
test_28.mjpeg.mkv	frame_000131.jpg	yes	none
test_28.mjpeg.mkv	frame_000136.jpg	yes	none
test_28.mjpeg.mkv	frame_000141.jpg	yes	none
```