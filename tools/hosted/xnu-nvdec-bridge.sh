#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Hardware-accelerated H.264/HEVC 4K60 decode bridge using Jetson nvv4l2decoder via gst-launch-1.0.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd || pwd)

NVDEC_FRAMES=${NVDEC_FRAMES:-120}
NVDEC_FPS=${NVDEC_FPS:-60}
NVDEC_WIDTH=${NVDEC_WIDTH:-3840}
NVDEC_HEIGHT=${NVDEC_HEIGHT:-2160}

usage() {
  cat <<'EOF'
Usage:
  xnu-nvdec-bridge.sh --self-test [--keep]
  xnu-nvdec-bridge.sh --decode <input_file> [--codec h264|h265] [--out tcp://0.0.0.0:PORT|mjpeg://PORT|fakesink]
  xnu-nvdec-bridge.sh --help

Options:
  --self-test           Synthesize a 4K H.264 clip in .tmp/ and benchmark nvv4l2decoder
  --keep                Keep the synthesized self-test clip instead of deleting it
  --decode <file>       Decode input video file via nvv4l2decoder
  --codec h264|h265     Input codec (default: h264, or auto from .h265/.hevc/.265)
  --out <target>        Output sink: fakesink (default), tcp://HOST:PORT, or mjpeg://[HOST:]PORT
  --help                Show this help message

Environment:
  NVDEC_FRAMES          Self-test frame count (default: 120)
  NVDEC_FPS             Self-test frame rate metadata (default: 60)
  NVDEC_WIDTH           Self-test width (default: 3840)
  NVDEC_HEIGHT          Self-test height (default: 2160)
EOF
}

MODE=""
KEEP_CLIP=0
INPUT_FILE=""
CODEC=""
OUT_TARGET="fakesink"

while [ $# -gt 0 ]; do
  case "$1" in
    --self-test) MODE=selftest ;;
    --keep) KEEP_CLIP=1 ;;
    --decode)
      MODE=decode
      shift
      [ $# -gt 0 ] || { echo "--decode requires an input file" >&2; exit 2; }
      INPUT_FILE=$1
      ;;
    --codec)
      shift
      [ $# -gt 0 ] || { echo "--codec requires h264 or h265" >&2; exit 2; }
      CODEC=$1
      ;;
    --out)
      shift
      [ $# -gt 0 ] || { echo "--out requires a target" >&2; exit 2; }
      OUT_TARGET=$1
      ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[ -n "$MODE" ] || { usage >&2; exit 2; }

require_gst() {
  command -v gst-launch-1.0 >/dev/null 2>&1 || { echo "gst-launch-1.0 not found" >&2; exit 1; }
  command -v gst-inspect-1.0 >/dev/null 2>&1 || { echo "gst-inspect-1.0 not found" >&2; exit 1; }
  gst-inspect-1.0 nvv4l2decoder >/dev/null 2>&1 || { echo "GStreamer element nvv4l2decoder not available" >&2; exit 1; }
}

resolve_tmpdir() {
  local dir
  if [ -n "${XNU_NVDEC_TMPDIR:-}" ] && [ "${XNU_NVDEC_TMPDIR}" != /tmp ]; then
    dir=$XNU_NVDEC_TMPDIR
  elif mkdir -p "$REPO_ROOT/.tmp" 2>/dev/null && [ -w "$REPO_ROOT/.tmp" ]; then
    dir="$REPO_ROOT/.tmp"
  else
    dir="$(pwd)/.tmp"
    mkdir -p "$dir"
  fi
  echo "$dir"
}

_NVDEC_CLEANUP_CLIP=""
cleanup_selftest_clip() {
  [ "${KEEP_CLIP:-0}" = 1 ] || [ -z "${_NVDEC_CLEANUP_CLIP:-}" ] || rm -f "$_NVDEC_CLEANUP_CLIP"
}

run_selftest() {
  require_gst
  local tmpdir clip t0 t1 elapsed fps enc_ok=0
  tmpdir=$(resolve_tmpdir)
  clip="$tmpdir/nvdec-4k-selftest-$$.h264"
  _NVDEC_CLEANUP_CLIP="$clip"
  trap cleanup_selftest_clip EXIT

  if gst-inspect-1.0 nvv4l2h264enc >/dev/null 2>&1 && gst-inspect-1.0 nvvidconv >/dev/null 2>&1; then
    gst-launch-1.0 -q videotestsrc num-buffers="$NVDEC_FRAMES" is-live=false pattern=smpte ! \
      "video/x-raw,width=$NVDEC_WIDTH,height=$NVDEC_HEIGHT,framerate=${NVDEC_FPS}/1,format=NV12" ! \
      nvvidconv ! "video/x-raw(memory:NVMM),format=NV12" ! \
      nvv4l2h264enc bitrate=20000000 ! h264parse ! "video/x-h264,stream-format=byte-stream" ! \
      filesink location="$clip" && enc_ok=1
  elif gst-inspect-1.0 x264enc >/dev/null 2>&1; then
    gst-launch-1.0 -q videotestsrc num-buffers="$NVDEC_FRAMES" is-live=false pattern=smpte ! \
      "video/x-raw,width=$NVDEC_WIDTH,height=$NVDEC_HEIGHT,framerate=${NVDEC_FPS}/1,format=I420" ! \
      x264enc speed-preset=ultrafast tune=zerolatency bitrate=20000 ! h264parse ! "video/x-h264,stream-format=byte-stream" ! \
      filesink location="$clip" && enc_ok=1
  else
    echo "no H.264 encoder found (need nvv4l2h264enc or x264enc)" >&2
    exit 1
  fi

  [ "$enc_ok" = 1 ] && [ -s "$clip" ] || { echo "failed to generate 4K H.264 clip ($clip)" >&2; exit 1; }

  t0=$(date +%s%N)
  if ! gst-launch-1.0 -q filesrc location="$clip" ! h264parse ! nvv4l2decoder ! fakesink sync=false; then
    # Retry via nvvidconv if the Jetson L4T GStreamer build requires NVMM caps conversion before fakesink.
    gst-inspect-1.0 nvvidconv >/dev/null 2>&1 || exit 1
    t0=$(date +%s%N)
    gst-launch-1.0 -q filesrc location="$clip" ! h264parse ! nvv4l2decoder ! nvvidconv ! fakesink sync=false
  fi
  t1=$(date +%s%N)

  elapsed=$(awk -v t0="$t0" -v t1="$t1" 'BEGIN { e = (t1 - t0) / 1000000000.0; if (e <= 0) e = 0.0001; printf "%.4f", e }')
  fps=$(awk -v n="$NVDEC_FRAMES" -v e="$elapsed" 'BEGIN { printf "%.2f", n / e }')
  echo "NVDEC_4K_SELFTEST=PASS frames=$NVDEC_FRAMES elapsed_s=$elapsed fps=$fps decoder=nvv4l2decoder"
  [ "$KEEP_CLIP" = 1 ] && echo "clip=$clip" || true
}

run_decode() {
  require_gst
  [ -r "$INPUT_FILE" ] || { echo "input file not readable: $INPUT_FILE" >&2; exit 1; }

  if [ -z "$CODEC" ]; then
    case "$INPUT_FILE" in
      *.h265|*.hevc|*.265) CODEC=h265 ;;
      *) CODEC=h264 ;;
    esac
  fi

  local parser demux=() sink=() addr host port
  case "$CODEC" in
    h264|H264) parser="h264parse" ;;
    h265|H265|hevc|HEVC) parser="h265parse" ;;
    *) echo "unsupported codec: $CODEC (expected h264 or h265)" >&2; exit 2 ;;
  esac

  case "$INPUT_FILE" in
    *.mp4|*.MP4|*.mov|*.MOV) demux=(qtdemux name=d d.video_0 ! queue !) ;;
    *.mkv|*.MKV) demux=(matroskademux ! queue !) ;;
    *.ts|*.TS) demux=(tsdemux ! queue !) ;;
  esac

  case "$OUT_TARGET" in
    fakesink)
      sink=(fakesink sync=false)
      ;;
    tcp://*)
      addr=${OUT_TARGET#tcp://}
      host=${addr%:*}
      port=${addr##*:}
      [ -n "$host" ] && [ -n "$port" ] && [ "$host" != "$port" ] || { echo "invalid tcp target: $OUT_TARGET" >&2; exit 2; }
      sink=(nvvidconv ! video/x-raw,format=NV12 ! tcpserversink host="$host" port="$port" sync=false)
      ;;
    mjpeg://*)
      addr=${OUT_TARGET#mjpeg://}
      if [[ "$addr" == *:* ]]; then
        host=${addr%:*}
        port=${addr##*:}
      else
        host="0.0.0.0"
        port=$addr
      fi
      [ -n "$port" ] || { echo "invalid mjpeg target: $OUT_TARGET" >&2; exit 2; }
      sink=(nvvidconv ! video/x-raw,format=I420 ! jpegenc ! multipartmux boundary=frame ! tcpserversink host="$host" port="$port" sync=false)
      ;;
    *)
      echo "unsupported --out target: $OUT_TARGET" >&2
      exit 2
      ;;
  esac

  exec gst-launch-1.0 -e filesrc location="$INPUT_FILE" ! ${demux[@]+"${demux[@]}"} "$parser" ! nvv4l2decoder ! "${sink[@]}"
}

case "$MODE" in
  selftest) run_selftest ;;
  decode) run_decode ;;
esac
