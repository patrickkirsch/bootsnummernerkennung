# project goal

At the dhfk they do local/regional and national chanpionship in rowing (canoe rowing). Now there is the growing problem that those sub-prime event have more and more problems finding volunteers which act as section chiefs, so take time of the participants at each section. The idea is to place 'cheap' cameras along the track and recognise rower, as they pass by. 

**problem**

* non-professional camera have rather blurry images, so it hard to recognise imagery without halucinations
* must ber perfomed in near-realtime, since the trainers want instant feedback
* very edge, location is remote and uplink ist questionable
* low budget, since most competition are only minimal funded

# general scenario

- tp: prefill is CPU bound
- tg: generation is memory bound

## hardware sceanrio
### 1) raspberry pi hat+ 2

- 26 TOPS
- 40 TOPS (INT4) 

- Hailo is optimized for static graph CNN-style inference, not autoregressive transformers.
- There exists a Volo optimised model for the AI hat promising about 100-300fps

### 2) macbook m4

- 40 TOPS
- 120GB/s memory bandwidth

## cpu performance

**M4:**
  - prefill: 1600 tok/s
  - gen: 274 tok/s

**estimated Pi 5 CPU:**
  - prefill: ~30–80 tok/s
  - gen: ~5–20 tok/s

**estimated With AI HAT:**
  - prefill: 50 → 100–150 tok/s
  - generation: still ~5–20 tok/s

## Liquid vs other VL-models, e.g. Qwen3-VML

so if comparing Qwen3-VL with LFM2-VL the difference lies in the internal architecture.

Qwen, has taken the traditional approach of doing the transformer through a classic KV-cache and fully iterating over the model. This gives a lot of 'intelligence' to evaluate very complex scenarios, like guessing the location from a picture. For simple tasks, like OCR, object detection this level of detail is quite a lot of overhead (memory bandwidth bound).

Liquid, has a loop-based LLM transformer. This allows the LLm to loop over the encoded image faster, since it does not have to apply a full KV-cache to each layer presented. This make the eval far more focuses and it scales with prompt complexity. This is a good fit, since our task is very limited in intelligence, and we are memory bandwith bound.

For the image encoding (prefill), this has no effect.

## Liquid recommendations for Image prefill

- a 256×384 image generates 96 image tokens, 
- a 384×680 image produces 240 tokens, and 
- a 1000×3000 image yields 1,020 tokens.

# run 1 (org image)

```bash
echo "/image out/test_34_000260.jpg\ngive me the number on the canoe in the format: canoe: {number}\n/quit" | llama-mtmd-cli -hf LiquidAI/LFM2-VL-450M-GGUF:Q4_0 -c 4096 --temp 0.1

llama_perf_context_print:        load time =      77.68 ms
llama_perf_context_print: prompt eval time =    1431.81 ms /  2337 tokens (    0.61 ms per token,  1632.20 tokens per second)
llama_perf_context_print:        eval time =      21.02 ms /     6 runs   (    3.50 ms per token,   285.39 tokens per second)
llama_perf_context_print:       total time =    1525.51 ms /  2343 tokens
llama_perf_context_print:    graphs reused =          5
ggml_metal_free: deallocating
ggml_metal_free: deallocating
```

tp: 1632
tg: 285

# run 2 (1080p)

```bash
printf '/image small/test_34_000260.jpg\nRead only the visible canoe number. Reply exactly in this format: canoe: {number}\n/quit\n' \
| llama-mtmd-cli -hf LiquidAI/LFM2-VL-450M-GGUF:Q4_0 -c 4096 --temp 0.1

llama_perf_context_print:        load time =      79.49 ms
llama_perf_context_print: prompt eval time =    1454.81 ms /  2339 tokens (    0.62 ms per token,  1607.77 tokens per second)
llama_perf_context_print:        eval time =      10.95 ms /     3 runs   (    3.65 ms per token,   274.00 tokens per second)
llama_perf_context_print:       total time =    1513.83 ms /  2342 tokens
llama_perf_context_print:    graphs reused =          2
ggml_metal_free: deallocating
ggml_metal_free: deallocating
```

tp: 1607
tg: 274

# run 3 (720p)

- way faster prefill (about 2x), but the output was wrong.

# Resume

* Raspberry can run CNN for classification but no transformer models (or limited)
* Transformer Model takes about 1.5s on a Macbook to read a single image (4k)
* Transformer Model on Raspberry is estimated at 15-20 seconds per image (4k)

## proposed solution

### hardware

* reduce resolution since it only increases compute requirements, but does not impact readability (HD and 4k have similar transformer results)
* less FPS required, high FPS are not helping with the recognistion
* reduce blur effect - capture raw video stream - maybe use shutter webcam
* if compute is not enough 2 machines are required, one for CNN, one for transformer

### software

* take the CNN to identify canoe on the river
* classify if a rower is in picture and take 4 pictures for every rower that the CNN classifies 'good image'
* maybe the CNN can cut down the image to less token (702p?) - has to be tested what resolution is needed, but Liquid Chunkd into 512x512 pixels
* transformer runs image recognistion, with a proper setup about 0.5 seconds per picture
* at 10 participant and 4 pictures - that is 40 pictures per pass, that the CNN can capture in realtime and pass on to the transformer
* transformer would take at about 5 seconds to parse those picture and give definitive result
* for future: maybe take more picture as fallback, if transformer has not enough information

* for the CCN strart with Volo since it has raspberry harware support
* for the Transformer us Liquid LFM2-VL, sinde the loop architecture saves a lot of memory and most of the 'intelligence' (like a Qwen3-VL-2B) would be wasted, and heavily earned through the KV-cache (for that we would need far more memory bandbwith)

# full test scripts

```bash
#!/usr/bin/env bash

MODEL="LiquidAI/LFM2-VL-450M-GGUF:Q4_0"

{
  for img in out/*.jpg; do
    printf "/image %s\n" "$img"
    printf "canoe number only: canoe: {number}\n"
    printf "/clear\n"
  done

  printf "/quit\n"
} | llama-mtmd-cli -hf "$MODEL" -c 32768 --temp 0.1 | grep -o 'canoe: [0-9]\+'
```

# full resize script

```bash
mkdir -p small
for img in out/*.jpg; do                                                                                                                     
  magick "$img" -resize 1920x1080 "small/$(basename "$img")"
done
```

# assemble script for full coverage.

in the current directory we have some mkv files, which contain mjpeg content. i want to extract those files to jpeg into a subdirectory and then run `llama-mtmd-cli -hf "LiquidAI/LFM2-VL-450M-GGUF:Q4_0" -c 32768 --temp 0.1 --image "$IMG" --prompt "Read only the visible canoe number. Reply exactly in this format: canoe: {number}"` for every picture and store the result per video. the i would like a summary of which video produced at least once the output of `canoe: 9`. can you write me abash script for it. i already have ffmpeg and imagemagick (magick) installed.

```bash
#!/usr/bin/env bash

set -euo pipefail
shopt -s nullglob

MODEL="${MODEL:-LiquidAI/LFM2-VL-450M-GGUF:Q4_0}"
CONTEXT="${CONTEXT:-32768}"
TEMP="${TEMP:-0.1}"
PROMPT="${PROMPT:-Read only the visible canoe number. Reply exactly in this format: canoe: {number}}"
OUT_ROOT="${OUT_ROOT:-canoe_scan}"
FORCE_EXTRACT="${FORCE_EXTRACT:-0}"
VIDEO_GLOB="${VIDEO_GLOB:-*.mjpeg.mkv}"

usage() {
  cat <<'EOF'
Usage: ./scan_canoe_numbers.sh

Scans all ./*.mjpeg.mkv files in the current directory.

Outputs:
  canoe_scan/<video-name>/frames/*.jpg
  canoe_scan/<video-name>/results.tsv
  canoe_scan/<video-name>/llama.log
  canoe_scan/summary_canoe_9.txt

Environment overrides:
  MODEL=...
  CONTEXT=32768
  TEMP=0.1
  PROMPT='...'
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

videos=( ./$VIDEO_GLOB )
if (( ${#videos[@]} == 0 )); then
  printf 'No videos matching %s found in %s\n' "$VIDEO_GLOB" "$PWD" >&2
  exit 1
fi

mkdir -p "$OUT_ROOT"

summary_file="$OUT_ROOT/summary_canoe_9.txt"
summary_tmp="$(mktemp)"
trap 'rm -f "$summary_tmp"' EXIT

printf 'Videos with at least one "canoe: 9"\n' > "$summary_tmp"
printf '===================================\n' >> "$summary_tmp"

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
  printf 'image\tresult\texit_code\n' >> "$results_file"

  saw_nine=0
  frame_count=0

  for img in "$frames_dir"/*.jpg; do
    ((frame_count += 1))
    img_name="$(basename "$img")"

    printf '[%s] frame %d: %s\n' "$video_name" "$frame_count" "$img_name"

    set +e
    raw_output="$(llama-mtmd-cli \
      -hf "$MODEL" \
      -c "$CONTEXT" \
      --temp "$TEMP" \
      --image "$img" \
      --prompt "$PROMPT" 2>&1)"
    rc=$?
    set -e

    result="$(printf '%s\n' "$raw_output" | grep -Eo 'canoe: [0-9]+' | tail -n 1 || true)"
    if [[ -z "$result" ]]; then
      result="NO_MATCH"
    fi

    printf '%s\t%s\t%s\n' "$img_name" "$result" "$rc" >> "$results_file"

    {
      printf '=== %s ===\n' "$img_name"
      printf 'exit_code: %s\n' "$rc"
      printf '%s\n' "$raw_output"
      printf '\n'
    } >> "$log_file"

    if [[ "$result" == "canoe: 9" ]]; then
      saw_nine=1
    fi
  done

  if (( frame_count == 0 )); then
    printf '[%s] no JPG frames were extracted\n' "$video_name" >&2
  fi

  if (( saw_nine == 1 )); then
    printf '%s\n' "$video_name" >> "$summary_tmp"
  fi
done

mv "$summary_tmp" "$summary_file"
trap - EXIT

printf '\nSummary written to %s\n' "$summary_file"
cat "$summary_file"
```