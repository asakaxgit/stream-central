#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# verify-streams.sh — Check live stream health via the AMS REST API
# ─────────────────────────────────────────────────────────────────────────────
# Queries the AMS management REST API and reports which streams are live,
# their viewer counts, and whether HLS manifests are reachable.
#
# Prerequisites: curl, jq
#   macOS:  brew install jq
#   Ubuntu: apt install jq
#
# Usage:
#   ./scripts/verify-streams.sh <ams-host> [app]
#
# Examples:
#   ./scripts/verify-streams.sh 45.79.100.200
#   ./scripts/verify-streams.sh 45.79.100.200 LiveApp
#
# For port-forwarded access:
#   kubectl port-forward -n antmedia svc/antmedia 5080:5080
#   ./scripts/verify-streams.sh localhost LiveApp
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

AMS_HOST="${1:?Usage: $0 <ams-host> [app]}"
APP="${2:-LiveApp}"
HTTP_PORT="${AMS_HTTP_PORT:-5080}"
BASE_URL="http://${AMS_HOST}:${HTTP_PORT}"
API_URL="${BASE_URL}/${APP}/rest/v2"

# Stream IDs to check individually (matches the ConfigMap in test-streamer)
TEST_STREAMS=(
    "test-bars-720p"
    "test-motion-1080p"
    "test-low-360p"
    "test-srt-bars"
    "test-srt-motion"
    "test-job-ondemand"
)

HR="────────────────────────────────────────────────"

echo "${HR}"
echo "  AMS host : ${AMS_HOST}:${HTTP_PORT}"
echo "  App      : ${APP}"
echo "  API      : ${API_URL}"
echo "${HR}"
echo ""

# ── 1. Cluster / version info ─────────────────────────────────────────────────
echo "▶ Server info"
VERSION=$(curl -sf "${BASE_URL}/${APP}/rest/v2/version" 2>/dev/null || echo "{}")
if [[ "${VERSION}" != "{}" ]]; then
    echo "  $(echo "${VERSION}" | jq -r '"Version: \(.versionName // "unknown") Build: \(.buildNumber // "unknown")"')"
else
    echo "  ⚠  Could not reach REST API — is AMS running and port 5080 reachable?"
    echo "     Try: kubectl port-forward -n antmedia svc/antmedia 5080:5080"
    exit 1
fi
echo ""

# ── 2. All active broadcasts ──────────────────────────────────────────────────
echo "▶ Active broadcasts"
BROADCASTS=$(curl -sf "${API_URL}/broadcasts/list/0/50" 2>/dev/null || echo "[]")
COUNT=$(echo "${BROADCASTS}" | jq 'length')

if [[ "${COUNT}" -eq 0 ]]; then
    echo "  ℹ  No active broadcasts found."
else
    echo "  Found ${COUNT} broadcast(s):"
    echo ""
    echo "${BROADCASTS}" | jq -r '.[] |
        "  ┌ Stream ID   : \(.streamId // "n/a")\n" +
        "  │ Status      : \(.status // "n/a")\n" +
        "  │ Type        : \(.type // "n/a")\n" +
        "  │ WebRTC view : \(.webRTCViewerCount // 0)\n" +
        "  │ HLS view    : \(.hlsViewerCount // 0)\n" +
        "  └ RTMP view   : \(.rtmpViewerCount // 0)"'
fi
echo ""

# ── 3. Probe individual test stream IDs ──────────────────────────────────────
echo "▶ Test stream checks"
for ID in "${TEST_STREAMS[@]}"; do
    STATUS=$(curl -sf "${API_URL}/broadcasts/${ID}" 2>/dev/null | jq -r '.status // "not_found"')

    if [[ "${STATUS}" == "broadcasting" ]]; then
        # Check HLS manifest reachability
        HLS_URL="${BASE_URL}/${APP}/streams/${ID}.m3u8"
        HLS_HTTP=$(curl -o /dev/null -sf -w "%{http_code}" "${HLS_URL}" 2>/dev/null || echo "000")

        if [[ "${HLS_HTTP}" == "200" ]]; then
            echo "  ✅  ${ID} — LIVE  |  HLS OK (${HLS_HTTP})"
        else
            echo "  ⚠   ${ID} — LIVE but HLS returned HTTP ${HLS_HTTP}"
        fi

    elif [[ "${STATUS}" == "not_found" ]]; then
        echo "  ⬜  ${ID} — not streaming"
    else
        echo "  🔴  ${ID} — status: ${STATUS}"
    fi
done
echo ""

# ── 4. Print viewer URLs for all live streams ─────────────────────────────────
echo "▶ Viewer URLs (for live streams)"
echo "${BROADCASTS}" | jq -r '.[].streamId' 2>/dev/null | while read -r ID; do
    echo "  ${ID}"
    echo "    HLS    : ${BASE_URL}/${APP}/streams/${ID}.m3u8"
    echo "    WebRTC : http://${AMS_HOST}:${HTTP_PORT}/${APP}/play.html?id=${ID}"
    echo "    RTMP   : rtmp://${AMS_HOST}:1935/${APP}/${ID}"
    echo "    VLC    : vlc rtmp://${AMS_HOST}:1935/${APP}/${ID}"
    echo ""
done

echo "${HR}"
echo "  REST API docs: http://${AMS_HOST}:${HTTP_PORT}/${APP}/apidoc"
echo "${HR}"
