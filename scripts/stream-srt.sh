#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# stream-srt.sh — Push a test SRT stream to Ant Media Server from your laptop
# ─────────────────────────────────────────────────────────────────────────────
# SRT (Secure Reliable Transport) is a low-latency alternative to RTMP.
# AMS Enterprise supports SRT ingestion (default port 4200).
#
# Prerequisites:
#   ffmpeg with SRT support:
#     macOS:  brew install ffmpeg          (SRT included by default)
#     Ubuntu: apt install ffmpeg libsrt-dev
#   Verify SRT support: ffmpeg -protocols 2>&1 | grep srt
#
# AMS SRT ingestion must be enabled:
#   Admin panel → Applications → LiveApp → Settings → SRT → Enable
#   Default port: 4200 (TCP+UDP) — expose it in antmedia-service.yaml if needed.
#
# Usage:
#   ./scripts/stream-srt.sh <ams-host> [mode] [duration]
#
# Examples:
#   ./scripts/stream-srt.sh 45.79.100.200
#   ./scripts/stream-srt.sh 45.79.100.200 motion 120
#   STREAM_KEY=mykey ./scripts/stream-srt.sh 45.79.100.200 bars
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

AMS_HOST="${1:?Usage: $0 <ams-host> [bars|motion|low|file] [duration]}"
MODE="${2:-bars}"
DURATION="${3:-0}"   # 0 = infinite

# AMS SRT URL format: srt://<host>:<port>?streamid=<app>/<stream-key>
# The streamid encodes both the AMS application and stream key.
SRT_PORT="${SRT_PORT:-4200}"
STREAM_KEY="${STREAM_KEY:-test-srt-${MODE}}"
APP="${APP:-LiveApp}"

# Build the SRT URL with streamid query parameter
# SRT caller mode: ffmpeg connects to AMS (AMS listens)
SRT_URL="srt://${AMS_HOST}:${SRT_PORT}?streamid=${APP}/${STREAM_KEY}&mode=caller&latency=120000"

DURATION_FLAG=()
[[ "${DURATION}" != "0" ]] && DURATION_FLAG=(-t "${DURATION}")

echo "────────────────────────────────────────────────"
echo "  AMS host   : ${AMS_HOST}"
echo "  Mode       : ${MODE}"
echo "  Stream key : ${STREAM_KEY}"
echo "  SRT URL    : ${SRT_URL}"
[[ "${DURATION}" != "0" ]] && echo "  Duration   : ${DURATION}s" || echo "  Duration   : ∞ (Ctrl-C to stop)"
echo "────────────────────────────────────────────────"
echo ""
echo "  Watch the stream (after SRT ingest → AMS re-publishes as RTMP/HLS/WebRTC):"
echo "    HLS    : http://${AMS_HOST}:5080/${APP}/streams/${STREAM_KEY}.m3u8"
echo "    WebRTC : https://${AMS_HOST}:5443/${APP}/play.html?id=${STREAM_KEY}"
echo "────────────────────────────────────────────────"
echo ""

# SRT transport streams must be MPEG-TS (not FLV)
COMMON_ENC=(
    -c:v libx264 -preset veryfast -tune zerolatency
    -c:a aac -ar 44100
    -f mpegts   # SRT carries MPEG-TS, not FLV
)

case "${MODE}" in

    bars)
        echo "[SRT] Streaming SMPTE colour bars 720p → ${SRT_URL}"
        ffmpeg -re \
            -f lavfi -i "smptehdbars=size=1280x720:rate=30" \
            -f lavfi -i "sine=frequency=1000:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 2000k -maxrate 2500k -bufsize 4000k \
            -b:a 128k \
            -g 60 -keyint_min 60 \
            "${DURATION_FLAG[@]}" \
            "${SRT_URL}"
        ;;

    motion)
        echo "[SRT] Streaming motion test pattern 1080p → ${SRT_URL}"
        ffmpeg -re \
            -f lavfi -i "testsrc2=size=1920x1080:rate=30" \
            -f lavfi -i "sine=frequency=440:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 4000k -maxrate 5000k -bufsize 8000k \
            -b:a 128k \
            -g 60 -keyint_min 60 \
            "${DURATION_FLAG[@]}" \
            "${SRT_URL}"
        ;;

    low)
        echo "[SRT] Streaming low-bitrate 360p → ${SRT_URL}"
        ffmpeg -re \
            -f lavfi -i "testsrc2=size=640x360:rate=15" \
            -f lavfi -i "sine=frequency=880:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 400k -maxrate 500k -bufsize 800k \
            -b:a 64k \
            -g 30 -keyint_min 30 \
            "${DURATION_FLAG[@]}" \
            "${SRT_URL}"
        ;;

    file)
        INPUT_FILE="${4:?ERROR: mode=file requires a file path as the fourth argument}"
        [[ -f "${INPUT_FILE}" ]] || { echo "ERROR: file not found: ${INPUT_FILE}"; exit 1; }
        echo "[SRT] Streaming file: ${INPUT_FILE} → ${SRT_URL}"
        ffmpeg -re \
            -stream_loop -1 \
            -i "${INPUT_FILE}" \
            "${COMMON_ENC[@]}" \
            -b:v 2500k -maxrate 3000k -bufsize 6000k \
            -b:a 128k \
            -g 60 \
            "${DURATION_FLAG[@]}" \
            "${SRT_URL}"
        ;;

    *)
        echo "ERROR: Unknown mode '${MODE}'. Choose: bars | motion | low | file"
        exit 1
        ;;
esac
