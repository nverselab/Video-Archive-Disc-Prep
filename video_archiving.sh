#!/bin/bash
set -euo pipefail

CD_BYTES=700000000
DVD_BYTES=4700000000
DVD_DL_BYTES=8500000000
USABLE_PERCENT=85
AUDIO_KBPS=192
SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
GUI_MODE=${VIDEO_ARCHIVE_GUI:-0}
INCLUDE_SUBTITLES=${VIDEO_ARCHIVE_INCLUDE_SUBTITLES:-1}
if [[ "$INCLUDE_SUBTITLES" != "0" && "$INCLUDE_SUBTITLES" != "1" ]]; then
  echo "Subtitle inclusion must be 1 (include) or 0 (exclude)."
  exit 1
fi
OUTPUT_FILE_TYPE=${VIDEO_ARCHIVE_OUTPUT_FILE_TYPE:-MKV}
OUTPUT_FILE_TYPE=$(printf '%s' "$OUTPUT_FILE_TYPE" | tr '[:lower:]' '[:upper:]')
case "$OUTPUT_FILE_TYPE" in
  MKV) OUTPUT_FILE_TYPE="MKV"; OUTPUT_EXTENSION="mkv"; HB_CONTAINER="av_mkv" ;;
  MP4) OUTPUT_FILE_TYPE="MP4"; OUTPUT_EXTENSION="mp4"; HB_CONTAINER="av_mp4" ;;
  *) echo "Unsupported output file type: $OUTPUT_FILE_TYPE (choose MKV or MP4)."; exit 1 ;;
esac
OVERHEAD_PERCENT=${VIDEO_ARCHIVE_OVERHEAD_PERCENT:-15}
if [[ ! "$OVERHEAD_PERCENT" =~ ^[0-9]+$ ]] || (( OVERHEAD_PERCENT > 30 )); then
  echo "Overhead reserve must be a whole percentage from 0 through 30."
  exit 1
fi
USABLE_PERCENT=$((100 - OVERHEAD_PERCENT))

COLOR_RESET=""
COLOR_BOLD=""
COLOR_RED=""
COLOR_GREEN=""
COLOR_CYAN=""
COLOR_YELLOW=""
if [[ -t 1 && -z "${NO_COLOR+x}" && "${TERM:-dumb}" != "dumb" ]]; then
  COLOR_RESET=$'\033[0m'
  COLOR_BOLD=$'\033[1m'
  COLOR_RED=$'\033[31m'
  COLOR_GREEN=$'\033[32m'
  COLOR_CYAN=$'\033[36m'
  COLOR_YELLOW=$'\033[33m'
fi

echo() {
  local message="$*"
  local color="$COLOR_CYAN"
  case "$message" in
    "") builtin printf '\n'; return ;;
    "Could not"*|"No supported"*|"No readable"*|"Invalid choice"*|*"failed"*|*"does not advertise"*|*"too little"*) color="$COLOR_RED" ;;
    *"required"*|*"not installed"*|*"unavailable"*|*"exceeds"*|*"too small"*|*"preserved"*|*"not feasible"*|*"Compression is required"*|*"already exists"*) color="$COLOR_YELLOW" ;;
    "Finished"*|*"complete"*|*"fits the source"*|*"within the reserved target"*|*"Progress popup opened"*) color="$COLOR_GREEN" ;;
    "Encoding:"*|"Benchmarking"*|"Estimated encode times"*) color="$COLOR_BOLD$COLOR_CYAN" ;;
  esac
  builtin printf '%s%s%s\n' "$color" "$message" "$COLOR_RESET"
}

colorize_stream() {
  # Keep HandBrake's live JSON status out of the timestamped run log.
  if [[ ! -w /dev/tty ]]; then
    cat >/dev/null
    return
  fi
  if [[ -n "$COLOR_CYAN" ]]; then
    awk -v color="$COLOR_CYAN" -v reset="$COLOR_RESET" \
      '{ printf "%s%s%s\n", color, $0, reset; fflush() }' >/dev/tty
  else
    cat >/dev/tty
  fi
}

SOURCE_PATH=${VIDEO_ARCHIVE_SOURCE_PATH:-}
if [[ -z "$SOURCE_PATH" ]]; then
  if (( GUI_MODE )); then
    echo "The graphical app did not provide a source file or folder."
    exit 1
  fi
  if ! read -r -p "${COLOR_BOLD}${COLOR_CYAN}File or folder containing videos: ${COLOR_RESET}" SOURCE_PATH; then
    echo "Could not read a source path. Run this script in an interactive Bash terminal."
    exit 1
  fi
  SOURCE_PATH="${SOURCE_PATH//\\ / }"
  if [[ "$SOURCE_PATH" == "~" ]]; then
    SOURCE_PATH="$HOME"
  elif [[ "$SOURCE_PATH" == "~/"* ]]; then
    SOURCE_PATH="$HOME/${SOURCE_PATH#~/}"
  fi
fi

SINGLE_FILE=0
if [[ -f "$SOURCE_PATH" ]]; then
  SOURCE_FILE_DIR=$(cd -- "$(dirname -- "$SOURCE_PATH")" 2>/dev/null && pwd -P) || {
    echo "The source file's folder does not exist."
    exit 1
  }
  SOURCE_FILE="$SOURCE_FILE_DIR/$(basename -- "$SOURCE_PATH")"
  INPUT_DIR="$SOURCE_FILE_DIR"
  SINGLE_FILE=1
elif [[ -d "$SOURCE_PATH" ]]; then
  if ! INPUT_DIR=$(cd -- "$SOURCE_PATH" 2>/dev/null && pwd -P); then
    echo "That folder does not exist."
    exit 1
  fi
else
  echo "The source path is not an existing file or folder: $SOURCE_PATH"
  exit 1
fi

if (( SINGLE_FILE )); then
  SOURCE_NAME=$(basename -- "$SOURCE_FILE")
  SOURCE_NAME=${SOURCE_NAME%.*}
  [[ -n "$SOURCE_NAME" ]] || SOURCE_NAME="video"
else
  SOURCE_NAME=${INPUT_DIR##*/}
  [[ -n "$SOURCE_NAME" ]] || SOURCE_NAME="root"
fi
SOURCE_PARENT=$(dirname "$INPUT_DIR")
if [[ "${VIDEO_ARCHIVE_ANALYZE_ONLY:-0}" != "1" ]]; then
  LOG_DIRECTORY=${VIDEO_ARCHIVE_LOG_DIRECTORY:-${VIDEO_ARCHIVE_DESTINATION_DIR:-$SOURCE_PARENT}}
  if ! LOG_DIRECTORY=$(cd -- "$LOG_DIRECTORY" 2>/dev/null && pwd -P); then
    echo "The log directory does not exist: ${VIDEO_ARCHIVE_LOG_DIRECTORY:-${VIDEO_ARCHIVE_DESTINATION_DIR:-$SOURCE_PARENT}}"
    exit 1
  fi
  LOG_TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
  LOG_FILE="$LOG_DIRECTORY/${SOURCE_NAME}_video_archive_${LOG_TIMESTAMP}_$$.log"
  if ! : >> "$LOG_FILE"; then
    echo "Could not create run log: $LOG_FILE" >&2
    exit 1
  fi
  exec > >(tee -a "$LOG_FILE") 2>&1
  echo "Run log: $LOG_FILE"
fi

if ! command -v ffprobe >/dev/null 2>&1; then
  echo "ffprobe is required to inspect video durations. Install with: brew install ffmpeg"
  exit 1
fi

FFPROBE_VERSION=$(ffprobe -version 2>&1 | sed -n '1p') || {
  echo "Could not run ffprobe. Check the FFmpeg installation."
  exit 1
}
printf '%sffprobe:%s %s\n' "$COLOR_CYAN" "$COLOR_RESET" "$FFPROBE_VERSION"

FILES=()
if (( SINGLE_FILE )); then
  case "$SOURCE_FILE" in
    *.[mM][pP]4|*.[mM]4[vV]|*.[mM][oO][vV]|*.[mM][kK][vV]|\
    *.[aA][vV][iI]|*.[wW][mM][vV]|*.[mM][pP][gG]|*.[mM][pP][eE][gG]|\
    *.[mM][tT][sS]|*.[mM]2[tT][sS]|*.[wW][eE][bB][mM]|*.[fF][lL][vV])
      FILES+=("$SOURCE_FILE")
      ;;
    *)
      echo "No supported video file selected: $SOURCE_FILE"
      exit 1
      ;;
  esac
else
  while IFS= read -r -d '' file; do
    FILES+=("$file")
  done < <(
    find "$INPUT_DIR" -type f \( \
      -iname '*.mp4' -o -iname '*.m4v' -o -iname '*.mov' -o \
      -iname '*.mkv' -o -iname '*.avi' -o -iname '*.wmv' -o \
      -iname '*.mpg' -o -iname '*.mpeg' -o -iname '*.mts' -o \
      -iname '*.m2ts' -o -iname '*.webm' -o -iname '*.flv' \
    \) -print0
  )
fi

if (( ${#FILES[@]} == 0 )); then
  echo "No supported video files found."
  exit 1
fi

SOURCE_BYTES=0
TOTAL_SECONDS=0
TOTAL_AUDIO_TRACK_SECONDS=0
SUBTITLE_PACKET_BYTES=0
SUBTITLE_TRACK_COUNT=0
AUDIO_TRACKS_PER_FILE=()
DURATIONS_PER_FILE=()

echo "Estimating subtitle packet data and planning subtitle/container allowances."

get_duration() {
  local file="$1"
  local duration

  duration=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$file" 2>/dev/null) || duration=""
  if [[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]] && \
    awk -v value="$duration" 'BEGIN { exit !(value > 0) }'; then
    printf '%s\n' "$duration"
    return 0
  fi

  # Some containers omit format duration while individual streams have it.
  duration=$(ffprobe -v error -show_entries stream=duration \
    -of csv=p=0 "$file" 2>/dev/null | awk '
      $0 ~ /^[0-9]+([.][0-9]+)?$/ && ($0 + 0) > maximum { maximum = $0 + 0 }
      END { if (maximum > 0) printf "%.6f", maximum }
    ') || duration=""
  if [[ "$duration" =~ ^[0-9]+([.][0-9]+)?$ ]] && \
    awk -v value="$duration" 'BEGIN { exit !(value > 0) }'; then
    printf '%s\n' "$duration"
    return 0
  fi
  return 1
}

for file in "${FILES[@]}"; do
  size=$(stat -f%z "$file")
  if ! duration=$(get_duration "$file"); then
    echo "Could not determine a positive duration from the container or streams: $file"
    exit 1
  fi

  video_streams=$(ffprobe -v error -select_streams v \
    -show_entries stream=index -of csv=p=0 "$file" 2>/dev/null | awk 'NF {n++} END {print n+0}')
  if (( video_streams == 0 )); then
    echo "No readable video stream found: $file"
    exit 1
  fi

  audio_tracks=$(ffprobe -v error -select_streams a \
    -show_entries stream=index -of csv=p=0 "$file" 2>/dev/null | awk 'NF {n++} END {print n+0}')
  if ! subtitle_tracks=$(ffprobe -v error -select_streams s \
    -show_entries stream=index -of csv=p=0 "$file" 2>/dev/null | awk 'NF {n++} END {print n+0}'); then
    echo "Could not inspect subtitle streams in: $file"
    exit 1
  fi
  if (( subtitle_tracks > 0 )); then
    if ! subtitle_bytes=$(ffprobe -v error -select_streams s -show_packets \
      -show_entries packet=size -of csv=p=0 "$file" 2>/dev/null |
      awk '$0 ~ /^[0-9]+$/ { total += $0 } END { printf "%.0f\n", total }'); then
      echo "Could not estimate subtitle data in: $file"
      exit 1
    fi
    SUBTITLE_PACKET_BYTES=$((SUBTITLE_PACKET_BYTES + subtitle_bytes))
    SUBTITLE_TRACK_COUNT=$((SUBTITLE_TRACK_COUNT + subtitle_tracks))
  fi
  AUDIO_TRACKS_PER_FILE+=("$audio_tracks")
  DURATIONS_PER_FILE+=("$duration")

  SOURCE_BYTES=$((SOURCE_BYTES + size))
  TOTAL_SECONDS=$(awk -v a="$TOTAL_SECONDS" -v b="$duration" \
    'BEGIN { printf "%.3f", a+b }')
  TOTAL_AUDIO_TRACK_SECONDS=$(awk -v total="$TOTAL_AUDIO_TRACK_SECONDS" \
    -v duration="$duration" -v tracks="$audio_tracks" \
    'BEGIN { printf "%.3f", total + duration*tracks }')
done
SUBTITLE_BUDGET_BYTES=$(awk -v bytes="$SUBTITLE_PACKET_BYTES" '
  BEGIN { printf "%.0f\n", bytes * 1.25 }
')
SOURCE_FINGERPRINT=$(
  for file in "${FILES[@]}"; do
    stat -f '%z:%m' "$file"
    printf '%s\0' "$file"
  done | shasum -a 256 | awk '{ print $1 }'
)

CD_TARGET_BYTES=$((CD_BYTES * USABLE_PERCENT / 100))
DVD_TARGET_BYTES=$((DVD_BYTES * USABLE_PERCENT / 100))
DVD_DL_TARGET_BYTES=$((DVD_DL_BYTES * USABLE_PERCENT / 100))
DISC_NAMES=("CD-R" "DVD-R" "DVD-DL")
DISC_CAPACITIES=("$CD_BYTES" "$DVD_BYTES" "$DVD_DL_BYTES")
DISC_TARGETS=("$CD_TARGET_BYTES" "$DVD_TARGET_BYTES" "$DVD_DL_TARGET_BYTES")
VIDEO_KBPS_OPTIONS=()
ETA_OPTIONS=("not measured" "not measured" "not measured")
BENCHMARK_CACHE_REUSED=0
if (( INCLUDE_SUBTITLES )); then
  INFEASIBILITY_REASON="after audio, subtitle, and container allowances"
else
  INFEASIBILITY_REASON="after audio and container allowances"
fi

for index in 0 1 2; do
  if ! candidate_kbps=$(awk -v target_bytes="${DISC_TARGETS[$index]}" \
    -v total_seconds="$TOTAL_SECONDS" \
    -v audio_track_seconds="$TOTAL_AUDIO_TRACK_SECONDS" \
    -v audio_kbps="$AUDIO_KBPS" \
    -v include_subtitles="$INCLUDE_SUBTITLES" \
    -v subtitle_budget_bytes="$SUBTITLE_BUDGET_BYTES" '
    BEGIN {
      video_bits = target_bytes * 0.97 * 8 - audio_track_seconds * audio_kbps * 1000
      if (include_subtitles == 1) video_bits -= subtitle_budget_bytes * 8
      if (video_bits <= 0 || total_seconds <= 0) exit 1
      printf "%.0f", int(video_bits / total_seconds / 1000)
    }
  '); then
    candidate_kbps=0
  fi
  if (( candidate_kbps < 100 )); then
    candidate_kbps=0
  fi
  VIDEO_KBPS_OPTIONS+=("$candidate_kbps")
done

RECOMMENDED_INDEX=0
RECOMMENDED_DISTANCE=$((SOURCE_BYTES - DISC_CAPACITIES[0]))
if (( RECOMMENDED_DISTANCE < 0 )); then
  RECOMMENDED_DISTANCE=$((-RECOMMENDED_DISTANCE))
fi
for index in 1 2; do
  distance=$((SOURCE_BYTES - DISC_CAPACITIES[index]))
  if (( distance < 0 )); then
    distance=$((-distance))
  fi
  if (( distance < RECOMMENDED_DISTANCE )); then
    RECOMMENDED_INDEX=$index
    RECOMMENDED_DISTANCE=$distance
  fi
done
RECOMMENDED_CHOICE=$((RECOMMENDED_INDEX + 1))
RECOMMENDED_NAME=${DISC_NAMES[$RECOMMENDED_INDEX]}
if (( SOURCE_BYTES <= DISC_TARGETS[RECOMMENDED_INDEX] )); then
  RECOMMENDATION_REASON="this is the nearest nominal disc size, and the source total fits within its reserved target."
else
  RECOMMENDATION_REASON="this is the nearest nominal disc size; encoding must reduce the source size to fit its reserved target."
fi

echo
printf '%sTotal source size:%s %.2f GB (%s bytes)\n' \
  "$COLOR_BOLD" "$COLOR_RESET" \
  "$(awk -v bytes="$SOURCE_BYTES" 'BEGIN { printf "%.2f", bytes/1000000000 }')" \
  "$SOURCE_BYTES"
echo "Available media:   CD-R 700 MB, DVD-R 4.7 GB, DVD-DL 8.5 GB"
echo "Reserved overhead: ${OVERHEAD_PERCENT}% of nominal capacity"
echo "Reserved target:   ${USABLE_PERCENT}% of nominal capacity"
printf '%sRecommendation:%s %s%s%s because %s\n' \
  "$COLOR_BOLD" "$COLOR_RESET" "$COLOR_GREEN" "$RECOMMENDED_NAME" \
  "$COLOR_RESET" "$RECOMMENDATION_REASON"
if (( SOURCE_BYTES > DISC_TARGETS[RECOMMENDED_INDEX] )); then
  printf '%sCompression is required: source size is above this option\x27s reserved target.%s\n' \
    "$COLOR_YELLOW" "$COLOR_RESET"
else
  printf '%sSource size is within this option\x27s reserved target.%s\n' \
    "$COLOR_CYAN" "$COLOR_RESET"
fi
echo "Disc choice rounds to the nearest nominal capacity; final encoded size is measured separately."
if (( SOURCE_BYTES <= DISC_TARGETS[RECOMMENDED_INDEX] )) && (( ! GUI_MODE )); then
  echo "The recommended disc already fits the source within the reserved target; no size-reduction encode is needed."
  echo "Estimated encode time for $RECOMMENDED_NAME: N/A"
  read -r -p "${COLOR_BOLD}${COLOR_CYAN}Exit now without encoding or creating output files? [Y/n]: ${COLOR_RESET}" EXIT_WITHOUT_CHANGES
  if [[ ! "$EXIT_WITHOUT_CHANGES" =~ ^[Nn]$ ]]; then
    exit 0
  fi
fi

if (( GUI_MODE )) && [[ "${VIDEO_ARCHIVE_INSTALL_HANDBRAKE:-0}" == "1" ]] && \
  ! command -v HandBrakeCLI >/dev/null 2>&1; then
  if ! command -v brew >/dev/null 2>&1; then
    echo "HandBrakeCLI is required to encode, but Homebrew was not found."
    exit 1
  fi
  echo "Installing HandBrakeCLI with Homebrew before running ETA benchmarks."
  if ! brew install handbrake; then
    echo "HandBrake installation failed."
    exit 1
  fi
  BREW_PREFIX=$(brew --prefix)
  PATH="$BREW_PREFIX/bin:$BREW_PREFIX/sbin:$PATH"
  export PATH
  hash -r
fi

HANDBRAKE_AVAILABLE=0
if command -v HandBrakeCLI >/dev/null 2>&1; then
  HANDBRAKE_AVAILABLE=1
  HB_VERSION=$(HandBrakeCLI --version 2>&1) || {
    echo "Could not run HandBrakeCLI. Check the installation."
    exit 1
  }
  printf 'HandBrakeCLI: %s\n' "${HB_VERSION%%$'\n'*}"

  # Fail early when this installation does not provide the options used below.
  HB_HELP=$(HandBrakeCLI --help 2>&1 || true)
  for option in --input --output --format --encoder --encoder-preset \
    --encoder-profile --vb --multi-pass --turbo --all-audio --aencoder \
    --ab --stop-at --json; do
    if ! grep -F -- "$option" >/dev/null <<< "$HB_HELP"; then
      echo "This HandBrakeCLI does not advertise the required option: $option"
      echo "Update HandBrake and review its CLI reference before running this script."
      exit 1
    fi
  done
  if (( INCLUDE_SUBTITLES )) && ! grep -F -- --all-subtitles >/dev/null <<< "$HB_HELP"; then
    echo "This HandBrakeCLI does not advertise the required option: --all-subtitles"
    echo "Disable subtitle inclusion or update HandBrake before running this script."
    exit 1
  fi
fi

BENCHMARK_CACHE_FILE=${VIDEO_ARCHIVE_BENCHMARK_FILE:-}
if [[ -n "$BENCHMARK_CACHE_FILE" && -r "$BENCHMARK_CACHE_FILE" ]]; then
  CACHED_META_MATCH=0
  CACHED_MEDIA_COUNT=0
  CACHED_ETA_OPTIONS=()
  CACHED_MIN_BYTES=()
  CACHED_MAX_BYTES=()
  CACHED_MEDIA_SEEN=()
  while IFS=$'\t' read -r cache_kind cache_a cache_b cache_c cache_d cache_e cache_f cache_g cache_h cache_i cache_j; do
    case "$cache_kind" in
      META)
        if [[ "$cache_a" == "$OVERHEAD_PERCENT" &&
              "$cache_b" == "$SOURCE_BYTES" &&
              "$cache_c" == "$TOTAL_SECONDS" &&
              "$cache_d" == "$TOTAL_AUDIO_TRACK_SECONDS" &&
              "$cache_e" == "$HANDBRAKE_AVAILABLE" &&
              "$cache_f" == "$SOURCE_FINGERPRINT" &&
              "$cache_g" == "$OUTPUT_FILE_TYPE" &&
              "$cache_h" == "$INCLUDE_SUBTITLES" &&
              "$cache_i" == "$SUBTITLE_PACKET_BYTES" &&
              "$cache_j" == "5" ]]; then
          CACHED_META_MATCH=1
        fi
        ;;
      MEDIA)
        if [[ "$cache_a" =~ ^[0-2]$ && "$cache_c" =~ ^[0-9]+$ &&
              "$cache_d" =~ ^[0-9]+$ && "$cache_e" =~ ^[0-9]+$ ]]; then
          CACHED_ETA_OPTIONS[$cache_a]=$cache_b
          CACHED_MIN_BYTES[$cache_a]=$cache_c
          CACHED_MAX_BYTES[$cache_a]=$cache_d
          if [[ "${CACHED_MEDIA_SEEN[$cache_a]:-0}" != "1" ]]; then
            CACHED_MEDIA_SEEN[$cache_a]=1
            CACHED_MEDIA_COUNT=$((CACHED_MEDIA_COUNT + 1))
          fi
        fi
        ;;
    esac
  done < "$BENCHMARK_CACHE_FILE"
  if (( CACHED_META_MATCH && CACHED_MEDIA_COUNT == 3 )) && \
    [[ "${CACHED_MEDIA_SEEN[0]:-0}" == "1" &&
       "${CACHED_MEDIA_SEEN[1]:-0}" == "1" &&
       "${CACHED_MEDIA_SEEN[2]:-0}" == "1" ]]; then
    for index in 0 1 2; do
      ETA_OPTIONS[$index]=${CACHED_ETA_OPTIONS[$index]}
    done
    BENCHMARK_CACHE_REUSED=1
    echo "Using benchmark results from source analysis."
  fi
fi

CPU_MODEL=$(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -m)
CPU_CORES=$(sysctl -n hw.ncpu 2>/dev/null || printf 'unknown')
SAMPLE_SECONDS=$(awk -v duration="${DURATIONS_PER_FILE[0]}" \
  'BEGIN { if (duration < 10) printf "%.3f", duration; else print "10" }')

echo
echo "Host: $CPU_MODEL ($CPU_CORES logical CPUs)"
echo "ETA method: automatic 2-pass sample encode of the first video, extrapolated across total duration."
echo "This can take a little while and is an estimate; different resolutions and content encode at different speeds."
if (( HANDBRAKE_AVAILABLE )); then
  echo "Running short benchmarks for each feasible disc option."
else
  echo "HandBrakeCLI is not installed; compression ETAs are unavailable until encoding is requested."
  for index in 0 1 2; do
    if (( SOURCE_BYTES <= DISC_TARGETS[index] )); then
      ETA_OPTIONS[$index]="N/A (fits without size reduction)"
    elif (( VIDEO_KBPS_OPTIONS[index] == 0 )); then
      ETA_OPTIONS[$index]="not feasible $INFEASIBILITY_REASON"
    else
      ETA_OPTIONS[$index]="unavailable (HandBrakeCLI not installed)"
    fi
  done
fi

if (( HANDBRAKE_AVAILABLE && ! BENCHMARK_CACHE_REUSED )); then
  BENCH_DIR=$(mktemp -d "${TMPDIR:-/tmp}/video-archive-bench.XXXXXX")
  HANDBRAKE_PID=""
  cleanup_benchmark() {
    if [[ -n "${HANDBRAKE_PID:-}" ]]; then
      kill "$HANDBRAKE_PID" 2>/dev/null || true
      wait "$HANDBRAKE_PID" 2>/dev/null || true
    fi
    if [[ -n "${BENCH_DIR:-}" && -d "$BENCH_DIR" ]]; then
      rm -rf "$BENCH_DIR"
    fi
  }
  trap cleanup_benchmark EXIT
  trap 'exit 130' INT TERM

  BENCH_AUDIO_ARGS=()
  BENCH_SUBTITLE_ARGS=()
  if (( AUDIO_TRACKS_PER_FILE[0] > 0 )); then
    BENCH_AUDIO_BITRATES="$AUDIO_KBPS"
    for ((track = 1; track < AUDIO_TRACKS_PER_FILE[0]; track++)); do
      BENCH_AUDIO_BITRATES+=",$AUDIO_KBPS"
    done
    BENCH_AUDIO_ARGS=(--aencoder av_aac --ab "$BENCH_AUDIO_BITRATES")
  fi
  if (( INCLUDE_SUBTITLES )); then
    BENCH_SUBTITLE_ARGS=(--all-subtitles)
  fi

  for index in 0 1 2; do
    if (( SOURCE_BYTES <= DISC_TARGETS[index] )); then
      ETA_OPTIONS[$index]="N/A (fits without size reduction)"
    fi

    if (( SOURCE_BYTES <= DISC_TARGETS[index] )); then
      ETA_OPTIONS[$index]="N/A (fits without size reduction)"
      continue
    fi
    if (( VIDEO_KBPS_OPTIONS[$index] == 0 )); then
      ETA_OPTIONS[$index]="not feasible $INFEASIBILITY_REASON"
      continue
    fi

    echo "Benchmarking ${DISC_NAMES[$index]} at ${VIDEO_KBPS_OPTIONS[$index]} kb/s..."
    BENCH_OUTPUT="$BENCH_DIR/benchmark_${index}.${OUTPUT_EXTENSION}"
    BENCH_START=$SECONDS
    HandBrakeCLI \
      --input "${FILES[0]}" \
      --output "$BENCH_OUTPUT" \
      --format "$HB_CONTAINER" \
      --encoder x264 \
      --encoder-preset slow \
      --encoder-profile main \
      --vb "${VIDEO_KBPS_OPTIONS[$index]}" \
      --multi-pass \
      --turbo \
      --stop-at "seconds:$SAMPLE_SECONDS" \
      --all-audio \
      ${BENCH_AUDIO_ARGS[@]+"${BENCH_AUDIO_ARGS[@]}"} \
      ${BENCH_SUBTITLE_ARGS[@]+"${BENCH_SUBTITLE_ARGS[@]}"} >/dev/null 2>&1 &
    HANDBRAKE_PID=$!
    if wait "$HANDBRAKE_PID"; then
      HANDBRAKE_PID=""
      BENCH_ELAPSED=$((SECONDS - BENCH_START))
      (( BENCH_ELAPSED > 0 )) || BENCH_ELAPSED=1
      ETA_SECONDS=$(awk -v elapsed="$BENCH_ELAPSED" \
        -v total="$TOTAL_SECONDS" -v sample="$SAMPLE_SECONDS" \
        'BEGIN { printf "%.0f", elapsed * total / sample }')
      ETA_OPTIONS[$index]=$(awk -v seconds="$ETA_SECONDS" '
        BEGIN {
          seconds = int(seconds + 0.5)
          hours = int(seconds / 3600)
          minutes = int((seconds % 3600) / 60)
          seconds = seconds % 60
          printf "%02d:%02d:%02d", hours, minutes, seconds
        }
      ')
    else
      HANDBRAKE_PID=""
      ETA_OPTIONS[$index]="benchmark failed"
    fi
  done

  cleanup_benchmark
  BENCH_DIR=""
  trap - EXIT
fi

echo
echo "Estimated encode times (HH:MM:SS):"
ESTIMATED_MIN_BYTES=()
ESTIMATED_MAX_BYTES=()
for index in 0 1 2; do
  if (( BENCHMARK_CACHE_REUSED )); then
    ESTIMATE_RANGE="${CACHED_MIN_BYTES[$index]} ${CACHED_MAX_BYTES[$index]}"
  elif (( SOURCE_BYTES <= DISC_TARGETS[index] )); then
    ESTIMATE_RANGE="$SOURCE_BYTES $SOURCE_BYTES"
  else
    ESTIMATE_RANGE=$(awk -v target="${DISC_TARGETS[$index]}" \
      -v capacity="${DISC_CAPACITIES[$index]}" '
      BEGIN {
        low = int(target * 0.9)
        high = int(target * 1.1)
        if (high > capacity) high = capacity
        printf "%.0f %.0f\n", low, high
      }
    ')
  fi
  read -r ESTIMATED_MIN_BYTES[$index] ESTIMATED_MAX_BYTES[$index] <<< "$ESTIMATE_RANGE"
  if (( SOURCE_BYTES <= DISC_TARGETS[index] )); then
    printf '  %s: %s\n' "${DISC_NAMES[$index]}" "${ETA_OPTIONS[$index]}"
  elif (( VIDEO_KBPS_OPTIONS[$index] > 0 )); then
    if (( index == RECOMMENDED_INDEX )); then
      printf '  %s%s: %s at %s kb/s video%s\n' "$COLOR_GREEN" \
        "${DISC_NAMES[$index]}" "${ETA_OPTIONS[$index]}" \
        "${VIDEO_KBPS_OPTIONS[$index]}" "$COLOR_RESET"
    else
      printf '  %s%s: %s at %s kb/s video%s\n' "$COLOR_CYAN" \
        "${DISC_NAMES[$index]}" "${ETA_OPTIONS[$index]}" \
        "${VIDEO_KBPS_OPTIONS[$index]}" "$COLOR_RESET"
    fi
  else
    printf '  %s%s: %s%s\n' "$COLOR_YELLOW" "${DISC_NAMES[$index]}" \
      "${ETA_OPTIONS[$index]}" "$COLOR_RESET"
  fi
done
echo
if [[ -n "$BENCHMARK_CACHE_FILE" ]]; then
  CACHE_TEMP="${BENCHMARK_CACHE_FILE}.tmp.$$"
  {
    printf 'META\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t5\n' "$OVERHEAD_PERCENT" \
      "$SOURCE_BYTES" "$TOTAL_SECONDS" "$TOTAL_AUDIO_TRACK_SECONDS" \
      "$HANDBRAKE_AVAILABLE" "$SOURCE_FINGERPRINT" "$OUTPUT_FILE_TYPE" \
      "$INCLUDE_SUBTITLES" "$SUBTITLE_PACKET_BYTES"
    for index in 0 1 2; do
      printf 'MEDIA\t%s\t%s\t%s\t%s\t%s\n' "$index" "${ETA_OPTIONS[$index]}" \
        "${ESTIMATED_MIN_BYTES[$index]}" "${ESTIMATED_MAX_BYTES[$index]}" \
        "${VIDEO_KBPS_OPTIONS[$index]}"
    done
    printf 'SUBTITLE\t%s\t%s\t%s\n' "$SUBTITLE_TRACK_COUNT" \
      "$SUBTITLE_PACKET_BYTES" "$SUBTITLE_BUDGET_BYTES"
  } > "$CACHE_TEMP"
  mv "$CACHE_TEMP" "$BENCHMARK_CACHE_FILE"
fi
if [[ "${VIDEO_ARCHIVE_ANALYZE_ONLY:-0}" == "1" ]]; then
  exit 0
fi
DISC_CHOICE=${VIDEO_ARCHIVE_DISC_CHOICE:-}
if [[ -z "$DISC_CHOICE" ]]; then
  read -r -p "${COLOR_BOLD}${COLOR_CYAN}Press Enter to use $RECOMMENDED_NAME, or enter 1-3 to override: ${COLOR_RESET}" DISC_CHOICE
  DISC_CHOICE=${DISC_CHOICE:-$RECOMMENDED_CHOICE}
fi

case "$DISC_CHOICE" in
  1) DISC_INDEX=0 ;;
  2) DISC_INDEX=1 ;;
  3) DISC_INDEX=2 ;;
  *) echo "Invalid choice. Enter 1, 2, or 3."; exit 1 ;;
esac

DISC_BYTES=${DISC_CAPACITIES[$DISC_INDEX]}
DISC_NAME=${DISC_NAMES[$DISC_INDEX]}
TARGET_BYTES=${DISC_TARGETS[$DISC_INDEX]}
VIDEO_KBPS=${VIDEO_KBPS_OPTIONS[$DISC_INDEX]}
if (( SOURCE_BYTES <= TARGET_BYTES )); then
  if (( GUI_MODE )); then
    if [[ "${VIDEO_ARCHIVE_FORCE_ENCODE:-0}" != "1" ]]; then
      echo "The selected disc already fits the source within the reserved target; no encoding is needed."
      exit 0
    fi
  else
  echo
  printf '%s%s fits the source files within the reserved target; encoding is not needed for size.%s\n' \
    "$COLOR_GREEN" "$DISC_NAME" "$COLOR_RESET"
  echo "ETA: N/A"
  read -r -p "${COLOR_BOLD}${COLOR_CYAN}Exit now without encoding or creating output files? [Y/n]: ${COLOR_RESET}" EXIT_WITHOUT_CHANGES
  if [[ ! "$EXIT_WITHOUT_CHANGES" =~ ^[Nn]$ ]]; then
    exit 0
  fi
  fi
fi
if (( VIDEO_KBPS == 0 )); then
  echo "The selected disc leaves too little space for the minimum video bitrate."
  exit 1
fi
DESTINATION_DIR=${VIDEO_ARCHIVE_DESTINATION_DIR:-$SOURCE_PARENT}
if ! DESTINATION_DIR=$(cd -- "$DESTINATION_DIR" 2>/dev/null && pwd -P); then
  echo "The destination directory does not exist: ${VIDEO_ARCHIVE_DESTINATION_DIR:-$SOURCE_PARENT}"
  exit 1
fi
OUTPUT_DIR="$DESTINATION_DIR/${SOURCE_NAME}_${DISC_NAME}_disc_ready"
if [[ -e "$OUTPUT_DIR" ]]; then
  echo "Output folder already exists: $OUTPUT_DIR"
  echo "Move or rename it before running this script; existing data is left untouched."
  exit 1
fi
if (( ! HANDBRAKE_AVAILABLE )); then
  if ! command -v brew >/dev/null 2>&1; then
    echo "HandBrakeCLI is required to encode, but Homebrew was not found."
    echo "Install Homebrew, then run: brew install handbrake"
    exit 1
  fi

  INSTALL_HANDBRAKE=${VIDEO_ARCHIVE_INSTALL_HANDBRAKE:-}
  if (( ! GUI_MODE )); then
    echo "HandBrakeCLI is not installed."
    read -r -p "${COLOR_BOLD}${COLOR_CYAN}Install it with 'brew install handbrake'? [y/N]: ${COLOR_RESET}" INSTALL_HANDBRAKE
  fi
  if [[ "$INSTALL_HANDBRAKE" =~ ^[Yy1]$ ]]; then
    if ! brew install handbrake; then
      echo "HandBrake installation failed."
      exit 1
    fi
    BREW_PREFIX=$(brew --prefix)
    PATH="$BREW_PREFIX/bin:$BREW_PREFIX/sbin:$PATH"
    export PATH
    hash -r
  else
    echo "HandBrakeCLI is required to continue."
    exit 1
  fi

  if ! command -v HandBrakeCLI >/dev/null 2>&1; then
    echo "HandBrakeCLI is still unavailable after installation."
    exit 1
  fi
  HB_VERSION=$(HandBrakeCLI --version 2>&1) || {
    echo "Could not run HandBrakeCLI. Check the installation."
    exit 1
  }
  printf '%sHandBrakeCLI:%s %s\n' "$COLOR_CYAN" "$COLOR_RESET" "${HB_VERSION%%$'\n'*}"
  HB_HELP=$(HandBrakeCLI --help 2>&1 || true)
  for option in --input --output --format --encoder --encoder-preset \
    --encoder-profile --vb --multi-pass --turbo --all-audio --aencoder \
    --ab --stop-at --json; do
    if ! grep -F -- "$option" >/dev/null <<< "$HB_HELP"; then
      echo "This HandBrakeCLI does not advertise the required option: $option"
      echo "Update HandBrake and review its CLI reference before running this script."
      exit 1
    fi
  done
  if (( INCLUDE_SUBTITLES )) && ! grep -F -- --all-subtitles >/dev/null <<< "$HB_HELP"; then
    echo "This HandBrakeCLI does not advertise the required option: --all-subtitles"
    echo "Disable subtitle inclusion or update HandBrake before running this script."
    exit 1
  fi
  HANDBRAKE_AVAILABLE=1
fi

echo
echo "Source size:        $((SOURCE_BYTES / 1000000)) MB"
echo "Videos found:       ${#FILES[@]}"
printf '%sCombined duration:%s %.0f seconds\n' "$COLOR_CYAN" "$COLOR_RESET" "$TOTAL_SECONDS"
echo "Disc:               $DISC_NAME"
echo "Target output size: $((TARGET_BYTES / 1000000)) MB (${USABLE_PERCENT}% of nominal capacity)"
echo "Video bitrate:      ${VIDEO_KBPS} kb/s average, shared across files"
echo "Audio:              selected tracks re-encoded as lossy AAC at ${AUDIO_KBPS} kb/s"
echo "                    HandBrake's automatic mixdown may change channel layouts."
if (( INCLUDE_SUBTITLES )); then
  printf 'Subtitles:          %s tracks; source packets %s bytes, planning allowance %s bytes (25%% margin).\n' \
    "$SUBTITLE_TRACK_COUNT" "$SUBTITLE_PACKET_BYTES" "$SUBTITLE_BUDGET_BYTES"
  echo "                    All HandBrake-recognized tracks requested; compatibility varies."
else
  echo "Subtitles:          excluded by user selection."
fi
if (( INCLUDE_SUBTITLES )); then
  echo "Video bitrate is budgeted after audio, subtitle, and container allowances."
else
  echo "Video bitrate is budgeted after audio and container allowances."
fi
echo "Container reserve:  3% of the planned target."
echo "The subtitle and container budgets are estimates; the final size is checked."
echo
if (( ! GUI_MODE )); then
  read -r -p "${COLOR_BOLD}${COLOR_CYAN}Proceed? [y/N]: ${COLOR_RESET}" CONFIRM
  [[ "$CONFIRM" =~ ^[Yy]$ ]] || exit 0
fi

WORK_DIR=$(mktemp -d "${OUTPUT_DIR}.tmp.XXXXXX")
PROGRESS_DIR_OWNED=0
if [[ -n "${VIDEO_ARCHIVE_PROGRESS_DIR:-}" ]]; then
  PROGRESS_DIR=$VIDEO_ARCHIVE_PROGRESS_DIR
  mkdir -p "$PROGRESS_DIR"
else
  PROGRESS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/video-archive-progress.XXXXXX")
  PROGRESS_DIR_OWNED=1
fi
STATUS_FILE="$PROGRESS_DIR/status.tsv"
PROGRESS_LOG="$PROGRESS_DIR/handbrake.jsonl"
PARTIAL_OUTPUTS_FILE=${VIDEO_ARCHIVE_PARTIAL_OUTPUTS_FILE:-}
if [[ -n "$PARTIAL_OUTPUTS_FILE" ]]; then
  : > "$PARTIAL_OUTPUTS_FILE"
fi
PROGRESS_UI_PID=""
HANDBRAKE_PID=""
OUTPUT_DIR_CREATED=0
cleanup() {
  if [[ -n "${HANDBRAKE_PID:-}" ]]; then
    kill "$HANDBRAKE_PID" 2>/dev/null || true
    wait "$HANDBRAKE_PID" 2>/dev/null || true
  fi
  if [[ -n "${PROGRESS_UI_PID:-}" ]]; then
    kill "$PROGRESS_UI_PID" 2>/dev/null || true
    wait "$PROGRESS_UI_PID" 2>/dev/null || true
  fi
  if (( ${PROGRESS_DIR_OWNED:-0} )) && [[ -n "${PROGRESS_DIR:-}" && -d "$PROGRESS_DIR" ]]; then
    rm -rf "$PROGRESS_DIR"
  fi
  local temp_output_paths=()
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
    temp_output_paths+=("$WORK_DIR")
  fi
  if (( ${OUTPUT_DIR_CREATED:-0} )) && [[ -d "$OUTPUT_DIR" ]]; then
    temp_output_paths+=("$OUTPUT_DIR")
  fi
  if (( ${#temp_output_paths[@]} > 0 )); then
    echo "Temporary or partial encoded output exists:"
    for temp_output in "${temp_output_paths[@]}"; do
      printf '  %s%s%s\n' "$COLOR_YELLOW" "$temp_output" "$COLOR_RESET"
      printf 'Partial output: %s\n' "$temp_output"
      if [[ -n "$PARTIAL_OUTPUTS_FILE" ]]; then
        printf '%s\n' "$temp_output" >> "$PARTIAL_OUTPUTS_FILE"
      fi
    done
    local remove_temp_outputs=""
    if [[ -t 0 ]]; then
      read -r -p "${COLOR_BOLD}${COLOR_YELLOW}Remove these encoded outputs? [y/N]: ${COLOR_RESET}" remove_temp_outputs || remove_temp_outputs=""
    fi
    if [[ "$remove_temp_outputs" =~ ^[Yy]$ ]]; then
      for temp_output in "${temp_output_paths[@]}"; do
        rm -rf "$temp_output"
      done
    else
      echo "Encoded outputs preserved. Inspect the paths listed above before rerunning."
    fi
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

if (( ! GUI_MODE )) && command -v swiftc >/dev/null 2>&1 && [[ -f "$SCRIPT_DIR/video_archiving_progress.swift" ]]; then
  if swiftc "$SCRIPT_DIR/video_archiving_progress.swift" \
    -o "$PROGRESS_DIR/video-archive-progress" \
    >"$PROGRESS_DIR/swift-build.log" 2>&1; then
    "$PROGRESS_DIR/video-archive-progress" "$STATUS_FILE" \
      >"$PROGRESS_DIR/popup.log" 2>&1 &
    PROGRESS_UI_PID=$!
    echo "Progress popup opened."
  elif (( ! GUI_MODE )); then
    echo "Progress popup could not be built; encoding will continue in the terminal."
  fi
elif (( ! GUI_MODE )); then
  echo "Progress popup helper unavailable; encoding will continue in the terminal."
fi

FALLBACK_SPEED=$(awk -F: -v eta="${ETA_OPTIONS[$DISC_INDEX]}" \
  -v duration="$TOTAL_SECONDS" '
  BEGIN {
    count = split(eta, parts, ":")
    if (count == 3 && duration > 0) print (parts[1] * 3600 + parts[2] * 60 + parts[3]) / duration
    else print 1
  }
')
COMPLETED_SECONDS=0
SECONDS=0
COMPLETED_WALL_SECONDS=0
write_progress_status() {
  printf '%s\t%s\t%s\t%.6f\t%.6f\t%.6f\t%.6f\t%s\t%s\n' \
    "$1" "${#FILES[@]}" "$2" "$3" "$4" "$TOTAL_SECONDS" \
    "$FALLBACK_SPEED" "$5" "$COMPLETED_WALL_SECONDS" > "$STATUS_FILE"
}

for i in "${!FILES[@]}"; do
  input="${FILES[$i]}"
  base=$(basename "$input")
  if [[ "$INPUT_DIR" == "/" ]]; then
    relative_path="${input#/}"
  else
    relative_path="${input#"$INPUT_DIR"/}"
  fi
  relative_dir="${relative_path%/*}"
  if [[ "$relative_dir" == "$relative_path" ]]; then
    relative_dir=""
  fi
  output_dir="$WORK_DIR"
  if [[ -n "$relative_dir" ]]; then
    output_dir="$WORK_DIR/$relative_dir"
    mkdir -p "$output_dir"
  fi

  name="${base%.*}"
  if [[ -z "$name" ]]; then
    name="$base"
  fi
  output="$output_dir/$name.$OUTPUT_EXTENSION"
  suffix=2
  while [[ -e "$output" ]]; do
    output="$output_dir/${name}_$suffix.$OUTPUT_EXTENSION"
    suffix=$((suffix + 1))
  done

  audio_args=()
  subtitle_args=()
  audio_tracks=${AUDIO_TRACKS_PER_FILE[$i]}
  if (( audio_tracks > 0 )); then
    audio_bitrates="$AUDIO_KBPS"
    for ((track = 1; track < audio_tracks; track++)); do
      audio_bitrates+=",$AUDIO_KBPS"
    done
    audio_args=(--aencoder av_aac --ab "$audio_bitrates")
  fi
  if (( INCLUDE_SUBTITLES )); then
    subtitle_args=(--all-subtitles)
  fi

  echo
  echo "Encoding: $base"
  display_name="${base//$'\t'/ }"
  display_name="${display_name//$'\n'/ }"
  : > "$PROGRESS_LOG"
  write_progress_status "$((i + 1))" "$display_name" \
    "${DURATIONS_PER_FILE[$i]}" "$COMPLETED_SECONDS" RUNNING
  if (( GUI_MODE )); then
    HandBrakeCLI --json \
      --input "$input" \
      --output "$output" \
      --format "$HB_CONTAINER" \
      --encoder x264 \
      --encoder-preset slow \
      --encoder-profile main \
      --vb "$VIDEO_KBPS" \
      --multi-pass \
      --turbo \
      --all-audio \
      ${audio_args[@]+"${audio_args[@]}"} \
      ${subtitle_args[@]+"${subtitle_args[@]}"} >"$PROGRESS_LOG" 2>&1 &
    HANDBRAKE_PID=$!
    if wait "$HANDBRAKE_PID"; then
      HANDBRAKE_PID=""
    else
      HANDBRAKE_STATUS=$?
      HANDBRAKE_PID=""
      echo "HandBrake failed while encoding: $base (exit $HANDBRAKE_STATUS)"
      exit 1
    fi
  elif HandBrakeCLI --json \
    --input "$input" \
    --output "$output" \
    --format "$HB_CONTAINER" \
    --encoder x264 \
    --encoder-preset slow \
    --encoder-profile main \
    --vb "$VIDEO_KBPS" \
    --multi-pass \
    --turbo \
    --all-audio \
    ${audio_args[@]+"${audio_args[@]}"} \
    ${subtitle_args[@]+"${subtitle_args[@]}"} 2>&1 | tee "$PROGRESS_LOG" | colorize_stream; then
    :
  else
    echo "HandBrake failed while encoding: $base"
    exit 1
  fi

  if [[ ! -s "$output" ]]; then
    echo "HandBrake did not create a non-empty output for: $base"
    exit 1
  fi
  COMPLETED_SECONDS=$(awk -v completed="$COMPLETED_SECONDS" \
    -v duration="${DURATIONS_PER_FILE[$i]}" \
    'BEGIN { printf "%.6f", completed + duration }')
  COMPLETED_WALL_SECONDS=$SECONDS
  (( COMPLETED_WALL_SECONDS > 0 )) || COMPLETED_WALL_SECONDS=1
done

ACTUAL_BYTES=$(find "$WORK_DIR" -type f -exec stat -f%z {} + | \
  awk '{ total += $1 } END { printf "%.0f\n", total }')
if (( ACTUAL_BYTES > DISC_BYTES )); then
  echo "Encoded output exceeds the selected disc capacity: $ACTUAL_BYTES bytes > $DISC_BYTES bytes."
  echo "Partial encodes will be removed; the original files are unchanged."
  exit 1
fi
if (( ACTUAL_BYTES > TARGET_BYTES )); then
  printf '%sEncoded output is above the reserved target but within the selected disc capacity.%s\n' \
    "$COLOR_YELLOW" "$COLOR_RESET"
fi

if ! mkdir "$OUTPUT_DIR" 2>/dev/null; then
  echo "Output folder appeared while encoding; refusing to overwrite it: $OUTPUT_DIR"
  exit 1
fi
OUTPUT_DIR_CREATED=1
shopt -s dotglob
for output in "$WORK_DIR"/*; do
  [[ -e "$output" ]] || continue
  if ! mv "$output" "$OUTPUT_DIR/"; then
    echo "Could not safely publish encoded output. Partial output will be removed."
    exit 1
  fi
done
shopt -u dotglob
if ! rmdir "$WORK_DIR"; then
  echo "Could not clean the temporary output folder. Partial output will be removed."
  exit 1
fi
WORK_DIR=""
OUTPUT_DIR_CREATED=0
trap - EXIT

write_progress_status "${#FILES[@]}" "All videos" 0 "$TOTAL_SECONDS" DONE
if [[ -n "$PROGRESS_UI_PID" ]]; then
  wait "$PROGRESS_UI_PID" 2>/dev/null || true
  PROGRESS_UI_PID=""
fi
if (( PROGRESS_DIR_OWNED )) && [[ -n "$PROGRESS_DIR" && -d "$PROGRESS_DIR" ]]; then
  rm -rf "$PROGRESS_DIR"
fi

echo
echo "Finished. Measured output size: $ACTUAL_BYTES bytes."
echo "Encoded files are in:"
echo "$OUTPUT_DIR"
echo "Inspect the files and check the final disc image size before burning."
