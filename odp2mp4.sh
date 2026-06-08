#!/usr/bin/env bash
# odp2mp4.sh — Convert a LibreOffice Impress .odp (or .pptx/.ppt) file to an MP4
# video with each slide held for a fixed duration. No screen recording required.
#
# Dependencies: libreoffice, ffmpeg, pdftoppm (poppler-utils)
#   sudo apt install libreoffice ffmpeg poppler-utils
#
# Usage:
#   odp2mp4.sh [OPTIONS] <input.odp> <seconds_per_slide>
#
# Options:
#   -o, --output FILE      Output MP4 path (default: <input_basename>.mp4)
#   -r, --resolution WxH  Output resolution, e.g. 1920x1080 (default: 1920x1080)
#   -f, --fps FPS          Frames per second (default: 24)
#   -q, --quality CRF      FFmpeg CRF quality 0-51, lower = better (default: 18)
#   -k, --keep-temp        Keep temporary working directory after conversion
#   -h, --help             Show this help message

set -euo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────
OUTPUT=""
RESOLUTION="1920x1080"
FPS=24
CRF=18
KEEP_TEMP=false

# ── Helpers ───────────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
Usage:
  odp2mp4.sh [OPTIONS] <input.odp> <seconds_per_slide>

Options:
  -o, --output FILE      Output MP4 path (default: <input_basename>.mp4)
  -r, --resolution WxH  Output resolution, e.g. 1920x1080 (default: 1920x1080)
  -f, --fps FPS          Frames per second (default: 24)
  -q, --quality CRF      FFmpeg CRF quality 0-51, lower = better (default: 18)
  -k, --keep-temp        Keep temporary working directory after conversion
  -h, --help             Show this help message

Dependencies: libreoffice, ffmpeg, pdftoppm (poppler-utils)
  sudo apt install libreoffice ffmpeg poppler-utils
EOF
    exit "${1:-0}"
}

die() { echo "ERROR: $*" >&2; exit 1; }

check_dep() {
    command -v "$1" &>/dev/null || die "'$1' is not installed. Install with: $2"
}

# ── Argument parsing ──────────────────────────────────────────────────────────
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output)     OUTPUT="$2";     shift 2 ;;
        -r|--resolution) RESOLUTION="$2"; shift 2 ;;
        -f|--fps)        FPS="$2";        shift 2 ;;
        -q|--quality)    CRF="$2";        shift 2 ;;
        -k|--keep-temp)  KEEP_TEMP=true;  shift   ;;
        -h|--help)       usage 0 ;;
        -*)              die "Unknown option: $1" ;;
        *)               POSITIONAL+=("$1"); shift ;;
    esac
done

[[ ${#POSITIONAL[@]} -eq 2 ]] || { echo "ERROR: Expected exactly 2 positional arguments." >&2; usage 1; }

INPUT="${POSITIONAL[0]}"
DURATION="${POSITIONAL[1]}"

# ── Validate inputs ───────────────────────────────────────────────────────────
check_dep libreoffice "sudo apt install libreoffice"
check_dep ffmpeg      "sudo apt install ffmpeg"
check_dep pdftoppm    "sudo apt install poppler-utils"

[[ -f "$INPUT" ]] || die "Input file not found: $INPUT"

# seconds_per_slide must be a positive number (integers or decimals like 2.5)
if ! [[ "$DURATION" =~ ^[0-9]+([.][0-9]+)?$ ]] || (( $(echo "$DURATION <= 0" | bc -l) )); then
    die "seconds_per_slide must be a positive number, got: $DURATION"
fi

# Resolution must be WxH
if ! [[ "$RESOLUTION" =~ ^[0-9]+x[0-9]+$ ]]; then
    die "Resolution must be WxH format, e.g. 1920x1080, got: $RESOLUTION"
fi

# Default output filename: same directory/name as input, .mp4 extension
if [[ -z "$OUTPUT" ]]; then
    OUTPUT="${INPUT%.*}.mp4"
fi

WIDTH="${RESOLUTION%%x*}"
HEIGHT="${RESOLUTION##*x}"

# ── Temporary working directory ───────────────────────────────────────────────
WORK_DIR="$(mktemp -d /tmp/odp2mp4.XXXXXX)"
cleanup() {
    if [[ "$KEEP_TEMP" == false ]]; then
        rm -rf "$WORK_DIR"
    else
        echo "Temporary files kept at: $WORK_DIR"
    fi
}
trap cleanup EXIT

echo "==> odp2mp4: Converting '$INPUT'"
echo "    Output:         $OUTPUT"
echo "    Slide duration: ${DURATION}s"
echo "    Resolution:     ${WIDTH}x${HEIGHT}"
echo "    FPS:            $FPS"
echo "    CRF quality:    $CRF"
echo ""

# ── Step 1: ODP/PPTX → PDF via LibreOffice headless ──────────────────────────
echo "[1/4] Exporting slides to PDF via LibreOffice..."

# realpath ensures LibreOffice finds the file regardless of cwd
ABS_INPUT="$(realpath "$INPUT")"

libreoffice \
    --headless \
    --norestore \
    --nofirststartwizard \
    --convert-to pdf \
    --outdir "$WORK_DIR" \
    "$ABS_INPUT" \
    >/dev/null 2>&1

PDF_FILE="$(find "$WORK_DIR" -maxdepth 1 -name "*.pdf" | head -1)"
[[ -n "$PDF_FILE" ]] || die "LibreOffice did not produce a PDF. Is the file valid?"

# ── Step 2: PDF → PNG images via pdftoppm ────────────────────────────────────
echo "[2/4] Rasterising slides to images..."

# 192 DPI renders a standard 10×7.5-inch slide at 1920×1440 px,
# giving ffmpeg enough headroom to scale cleanly to any target resolution.
RENDER_DPI=192

pdftoppm \
    -png \
    -r "$RENDER_DPI" \
    "$PDF_FILE" \
    "$WORK_DIR/slide"

SLIDE_COUNT=$(find "$WORK_DIR" -maxdepth 1 -name "slide-*.png" | wc -l)
[[ "$SLIDE_COUNT" -gt 0 ]] || die "pdftoppm produced no images. The PDF may be corrupt."
echo "    Found $SLIDE_COUNT slide(s)."

# ── Step 3: Build FFmpeg concat list ─────────────────────────────────────────
echo "[3/4] Building video..."

CONCAT_LIST="$WORK_DIR/concat.txt"
> "$CONCAT_LIST"

# Each entry needs a file + duration; the final entry repeats the last image
# without a duration so ffmpeg knows where to stop (required by concat demuxer).
for IMG in $(find "$WORK_DIR" -maxdepth 1 -name "slide-*.png" | sort); do
    printf "file '%s'\n"    "$IMG"      >> "$CONCAT_LIST"
    printf "duration %s\n"  "$DURATION" >> "$CONCAT_LIST"
done
LAST_IMG=$(find "$WORK_DIR" -maxdepth 1 -name "slide-*.png" | sort | tail -1)
printf "file '%s'\n" "$LAST_IMG" >> "$CONCAT_LIST"

# ── Step 4: Encode MP4 ────────────────────────────────────────────────────────
# scale: fit inside target resolution, letterbox/pillarbox with black if needed
# yuv420p: required for broad player compatibility (QuickTime, VLC, browsers)
# -an: no audio track
# -movflags +faststart: optimise for streaming/web playback

ffmpeg \
    -y \
    -f concat \
    -safe 0 \
    -i "$CONCAT_LIST" \
    -vf "scale=${WIDTH}:${HEIGHT}:force_original_aspect_ratio=decrease,\
pad=${WIDTH}:${HEIGHT}:(ow-iw)/2:(oh-ih)/2:black,\
format=yuv420p" \
    -r "$FPS" \
    -c:v libx264 \
    -preset slow \
    -crf "$CRF" \
    -movflags +faststart \
    -an \
    "$OUTPUT" \
    2>&1 | grep -E "^(ffmpeg version|Input|Output|Stream|frame=|video:|Error)" || true

echo ""
echo "[4/4] Done!"
echo "    Output: $(realpath "$OUTPUT")"
if command -v du &>/dev/null; then
    SIZE=$(du -sh "$OUTPUT" 2>/dev/null | cut -f1)
    echo "    Size:   $SIZE"
fi
