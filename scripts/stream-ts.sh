#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# stream-ts.sh — Push a test MPEG-TS stream to Ant Media Server from your laptop
# ─────────────────────────────────────────────────────────────────────────────
# MPEG-TS can be delivered over:
#   udp://   — raw UDP datagrams (no connection, low overhead, multicast-capable)
#   tcp://   — TCP (reliable but adds latency)
#   http://  — HTTP chunked (AMS pulls; see the HLS-pull approach for that)
#
# Prerequisites:
#   ffmpeg installed locally (brew install ffmpeg / apt install ffmpeg)
#
# AMS Enterprise setup (required before this script works):
#   Admin panel → Applications → LiveApp → Settings → TS Ingest
#   Enable "MPEG-TS/UDP" and set the receive port (default: 4950).
#   Ensure port 4950 UDP is open in your LKE NodeBalancer / security group.
#
# Usage:
#   ./scripts/stream-ts.sh <ams-host> [mode] [transport] [duration]
#
#   mode       bars | motion | low | file   (default: bars)
#   transport  udp | tcp                    (default: udp)
#   duration   seconds, 0 = infinite        (default: 0)
#
# Examples:
#   ./scripts/stream-ts.sh 45.79.100.200
#   ./scripts/stream-ts.sh 45.79.100.200 motion udp 120
#   ./scripts/stream-ts.sh localhost bars tcp
#   TS_PORT=4950 STREAM_KEY=myts ./scripts/stream-ts.sh 45.79.100.200
#
# Port-forward (if NodeBalancer UDP is not set up yet):
#   kubectl port-forward -n antmedia svc/antmedia 4950:4950  # TCP only via kubectl
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

AMS_HOST="${1:?Usage: $0 <ams-host> [bars|motion|low|file] [udp|tcp] [duration]}"
MODE="${2:-bars}"
TRANSPORT="${3:-udp}"
DURATION="${4:-0}"

TS_PORT="${TS_PORT:-4950}"
STREAM_KEY="${STREAM_KEY:-test-ts-${MODE}}"

# Build the output URL
# UDP options:
#   pkt_size=1316  — standard TS-over-UDP MTU (188 * 7 bytes, fits in one UDP frame)
#   reuse=1        — allow address reuse (useful for multicast)
#   ttl=64         — IP TTL (relevant for multicast)
case "${TRANSPORT}" in
    udp)
        TARGET_URL="udp://${AMS_HOST}:${TS_PORT}?pkt_size=1316&reuse=1"
        ;;
    tcp)
        # TCP mode: ffmpeg listens for an incoming connection from AMS, OR connects out.
        # listen mode: AMS connects to ffmpeg → less common. Use with mode=listen.
        # caller mode (default): ffmpeg connects to AMS's TCP TS listener.
        TARGET_URL="tcp://${AMS_HOST}:${TS_PORT}"
        ;;
    *)
        echo "ERROR: Unknown transport '${TRANSPORT}'. Choose: udp | tcp"
        exit 1
        ;;
esac

DURATION_FLAG=()
[[ "${DURATION}" != "0" ]] && DURATION_FLAG=(-t "${DURATION}")

echo "────────────────────────────────────────────────"
echo "  AMS host   : ${AMS_HOST}"
echo "  Mode       : ${MODE}"
echo "  Transport  : ${TRANSPORT} (port ${TS_PORT})"
echo "  Stream key : ${STREAM_KEY}"
echo "  Target     : ${TARGET_URL}"
[[ "${DURATION}" != "0" ]] && echo "  Duration   : ${DURATION}s" || echo "  Duration   : ∞ (Ctrl-C to stop)"
echo "────────────────────────────────────────────────"
echo ""
echo "  NOTE: AMS must have TS ingestion enabled on port ${TS_PORT}."
echo "        Stream key/ID is configured in AMS admin (not the URL for TS)."
echo ""

# MPEG-TS output — no FLV, no RTMP framing
COMMON_ENC=(
    -c:v libx264 -preset veryfast -tune zerolatency
    -c:a aac -ar 44100
    -f mpegts
)

case "${MODE}" in

    bars)
        echo "[TS/${TRANSPORT}] Streaming SMPTE colour bars 720p → ${TARGET_URL}"
        ffmpeg -re \
            -f lavfi -i "smptehdbars=size=1280x720:rate=30" \
            -f lavfi -i "sine=frequency=1000:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 2000k -maxrate 2500k -bufsize 4000k \
            -b:a 128k \
            -g 60 -keyint_min 60 \
            "${DURATION_FLAG[@]}" \
            "${TARGET_URL}"
        ;;

    motion)
        echo "[TS/${TRANSPORT}] Streaming motion test pattern 1080p → ${TARGET_URL}"
        ffmpeg -re \
            -f lavfi -i "testsrc2=size=1920x1080:rate=30" \
            -f lavfi -i "sine=frequency=440:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 4000k -maxrate 5000k -bufsize 8000k \
            -b:a 128k \
            -g 60 -keyint_min 60 \
            "${DURATION_FLAG[@]}" \
            "${TARGET_URL}"
        ;;

    low)
        echo "[TS/${TRANSPORT}] Streaming low-bitrate 360p → ${TARGET_URL}"
        ffmpeg -re \
            -f lavfi -i "testsrc2=size=640x360:rate=15" \
            -f lavfi -i "sine=frequency=880:sample_rate=44100" \
            "${COMMON_ENC[@]}" \
            -b:v 400k -maxrate 500k -bufsize 800k \
            -b:a 64k \
            -g 30 -keyint_min 30 \
            "${DURATION_FLAG[@]}" \
            "${TARGET_URL}"
        ;;

    file)
        INPUT_FILE="${5:?ERROR: mode=file requires the file path as the fifth argument}"
        [[ -f "${INPUT_FILE}" ]] || { echo "ERROR: file not found: ${INPUT_FILE}"; exit 1; }
        echo "[TS/${TRANSPORT}] Streaming file loop: ${INPUT_FILE} → ${TARGET_URL}"
        ffmpeg -re \
            -stream_loop -1 \
            -i "${INPUT_FILE}" \
            "${COMMON_ENC[@]}" \
            -b:v 2500k -maxrate 3000k -bufsize 6000k \
            -b:a 128k \
            -g 60 \
            "${DURATION_FLAG[@]}" \
            "${TARGET_URL}"
        ;;

    *)
        echo "ERROR: Unknown mode '${MODE}'. Choose: bars | motion | low | file"
        exit 1
        ;;
esac

# ─────────────────────────────────────────────────────────────────────────────
# Serve an HLS playlist locally and let AMS pull it (alternative approach)
# ─────────────────────────────────────────────────────────────────────────────
# If you want to test HLS pull from your laptop instead of UDP push:
#
# Step 1 — Serve HLS on localhost:8080:
#   mkdir -p /tmp/hls
#   ffmpeg -re -f lavfi -i "smptehdbars=size=1280x720:rate=30" \
#     -f lavfi -i "sine=frequency=1000" \
#     -c:v libx264 -preset veryfast -c:a aac \
#     -f hls -hls_time 2 -hls_list_size 10 \
#     -hls_flags delete_segments+append_list \
#     -hls_segment_filename '/tmp/hls/seg-%03d.ts' \
#     /tmp/hls/stream.m3u8 &
#   python3 -m http.server 8080 --directory /tmp/hls
#
# Step 2 — Register the stream source with AMS (replace IP with your laptop's LAN IP):
#   curl -X POST http://<AMS_HOST>:5080/LiveApp/rest/v2/broadcasts/create \
#     -H 'Content-Type: application/json' \
#     -d '{"name":"test-hls-laptop","streamId":"test-hls-laptop",
#           "type":"streamSource",
#           "streamUrl":"http://<YOUR_LAPTOP_LAN_IP>:8080/stream.m3u8"}'
