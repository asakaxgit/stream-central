#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# stream-rtmp.sh — Push a test RTMP stream to Ant Media Server from your laptop
# ─────────────────────────────────────────────────────────────────────────────
# Prerequisites: ffmpeg installed locally (brew install ffmpeg / apt install ffmpeg)
#
# Usage:
#   ./scripts/stream-rtmp.sh <ams-host> [mode] [duration]
#
#   ams-host   IP or hostname of AMS (NodeBalancer IP or kubectl port-forward host)
#   mode       bars | motion | low | file | webcam   (default: bars)
#   duration   seconds, 0 = stream forever             (default: 0)
#
# Examples:
#   ./scripts/stream-rtmp.sh 45.79.100.200
#   ./scripts/stream-rtmp.sh 45.79.100.200 motion 120
#   ./scripts/stream-rtmp.sh localhost:1935 file /path/to/video.mp4
#   STREAM_KEY=mykey ./scripts/stream-rtmp.sh 45.79.100.200 bars
#
# Quick kubectl port-forward (no NodeBalancer needed):
#   kubectl port-forward -n antmedia svc/antmedia 1935:1935
#   ./scripts/stream-rtmp.sh localhost bars
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

AMS_HOST="${1:?Usage: $0 <ams-host> [bars|motion|low|file|webcam] [duration]}"
MODE="${2:-bars}"
ARG3="${3:-}"            # duration OR file path depending on mode
DURATION="${STREAM_DURATION:-0}"   # 0 = infinite; override via env or arg

APP="LiveApp"            # AMS application name (default app on AMS)
STREAM_KEY="${STREAM_KEY:-test-rtmp-${MODE}}"
RTMP_URL="rtmp://${AMS_HOST}:1935/${APP}/${STREAM_KEY}"

# If mode is "file" the third argument is the file path, not a duration
if [[ "${MODE}" == "file" ]]; then
    INPUT_FILE="${ARG3:?ERROR: mode=file requires a file path as the third argument}"
    [[ -f "${INPUT_FILE}" ]] || { echo "ERROR: file not found: ${INPUT_FILE}"; exit 1; }
elif [[ -n "${ARG3}" ]]; then
    DURATION="${ARG3}"
fi

DURATION_FLAG=()
[[ "${DURATION}" != "0" ]] && DURATION_FLAG=(-t "${DURATION}")

echo "────────────────────────────────────────────────"
echo "  AMS host   : ${AMS_HOST}"
echo "  Mode       : ${MODE}"
echo "  Stream key : ${STREAM_KEY}"
echo "  Target URL : ${RTMP_URL}"
[[ "${DURATION}" != "0" ]] && echo "  Duration   : ${DURATION}s" || echo "  Duration   : ∞ (Ctrl-C to stop)"
echo "────────────────────────────────────────────────"
echo ""
echo "  Watch the stream:"
echo "    HLS      : http://${AMS_HOST}:5080/${APP}/streams/${STREAM_KEY}.m3u8"
echo "    WebRTC   : https://${AMS_HOST}:5443/${APP}/play.html?id=${STREAM_KEY}"
echo "    RTMP pull: rtmp://${AMS_HOST}:1935/${APP}/${STREAM_KEY}"
echo "    VLC      : vlc rtmp://${AMS_HOST}:1935/${APP}/${STREAM_KEY}"
echo "────────────────────────────────────────────────"
echo ""

# ── Encoding parameters ───────────────────────────────────────────────────────
COMMON_ENC=(
    -c:v libx264 -preset veryfast -tune zerolatency
    -c:a aac -ar 44100
    -f flv
)

case "${MODE}" in

    bars)
        # Classic SMPTE HD colour bars — 720p 30fps 2 Mbps
        # Good for: colour calibration, audio sync checks
        echo "[RTMP] Streaming SMPTE colour bars 720p → ${RTMP_URL}"
        ffmpeg -re \
            -f lavfi -i "smptehdbars=size=1280x720:rate=30" \
            -f lavfi -i "sine=frequency=1000:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 2000k -maxrate 2500k -bufsize 4000k \
            -b:a 128k \
            -g 60 -keyint_min 60 \
            "${DURATION_FLAG[@]}" \
            "${RTMP_URL}"
        ;;

    motion)
        # Fast-moving test pattern — 1080p 30fps 4 Mbps
        # Good for: stress-testing encoder, checking GOP / keyframe alignment
        echo "[RTMP] Streaming motion test pattern 1080p → ${RTMP_URL}"
        ffmpeg -re \
            -f lavfi -i "testsrc2=size=1920x1080:rate=30" \
            -f lavfi -i "sine=frequency=440:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 4000k -maxrate 5000k -bufsize 8000k \
            -b:a 128k \
            -g 60 -keyint_min 60 \
            "${DURATION_FLAG[@]}" \
            "${RTMP_URL}"
        ;;

    low)
        # Low-bitrate mobile simulation — 360p 15fps 400 kbps
        # Good for: testing AMS adaptive bitrate fallback, poor-network behaviour
        echo "[RTMP] Streaming low-bitrate 360p mobile sim → ${RTMP_URL}"
        ffmpeg -re \
            -f lavfi -i "testsrc2=size=640x360:rate=15" \
            -f lavfi -i "sine=frequency=880:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 400k -maxrate 500k -bufsize 800k \
            -b:a 64k \
            -g 30 -keyint_min 30 \
            "${DURATION_FLAG[@]}" \
            "${RTMP_URL}"
        ;;

    file)
        # Loop a local video file (e.g. a pre-recorded show or sample clip)
        # Good for: realistic content tests, VOD-to-live simulations
        # Big Buck Bunny download: https://download.blender.org/peach/bigbuckbunny_movies/
        echo "[RTMP] Streaming file loop: ${INPUT_FILE} → ${RTMP_URL}"
        ffmpeg -re \
            -stream_loop -1 \
            -i "${INPUT_FILE}" \
            "${COMMON_ENC[@]}" \
            -b:v 2500k -maxrate 3000k -bufsize 6000k \
            -b:a 128k \
            -g 60 \
            "${DURATION_FLAG[@]}" \
            "${RTMP_URL}"
        ;;

    webcam)
        # Capture from the default local webcam + microphone
        # Good for: end-to-end WebRTC latency tests, manual QA
        # macOS uses avfoundation; Linux uses v4l2 / alsa — adjust as needed.
        OS="$(uname)"
        if [[ "${OS}" == "Darwin" ]]; then
            echo "[RTMP] Streaming macOS webcam → ${RTMP_URL}"
            echo "       List devices: ffmpeg -f avfoundation -list_devices true -i ''"
            ffmpeg -re \
                -f avfoundation -framerate 30 -video_size 1280x720 -i "0:0" \
                "${COMMON_ENC[@]}" \
                -b:v 2000k -maxrate 2500k -bufsize 4000k \
                -b:a 128k \
                "${DURATION_FLAG[@]}" \
                "${RTMP_URL}"
        else
            echo "[RTMP] Streaming Linux webcam → ${RTMP_URL}"
            echo "       List devices: v4l2-ctl --list-devices"
            ffmpeg -re \
                -f v4l2 -framerate 30 -video_size 1280x720 -i /dev/video0 \
                -f alsa -i default \
                "${COMMON_ENC[@]}" \
                -b:v 2000k -maxrate 2500k -bufsize 4000k \
                -b:a 128k \
                "${DURATION_FLAG[@]}" \
                "${RTMP_URL}"
        fi
        ;;

    *)
        echo "ERROR: Unknown mode '${MODE}'. Choose: bars | motion | low | file | webcam"
        exit 1
        ;;
esac
