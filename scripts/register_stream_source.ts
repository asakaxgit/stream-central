#!/usr/bin/env npx tsx
/**
 * register_stream_source.ts
 * AMS に外部 HLS URL を Stream Source として登録 / 削除する
 *
 * 実行方法（追加パッケージ不要）:
 *   npx tsx scripts/register_stream_source.ts --help
 *   npx tsx scripts/register_stream_source.ts \
 *       --ams-url    http://45.79.100.200:5080 \
 *       --stream-url http://example.com/live/stream.m3u8 \
 *       --stream-id  my-hls-source \
 *       --name       "My HLS Source"
 *
 *   # 削除
 *   npx tsx scripts/register_stream_source.ts \
 *       --ams-url   http://45.79.100.200:5080 \
 *       --stream-id my-hls-source \
 *       --delete
 *
 * 環境変数でも指定可能:
 *   AMS_URL=http://localhost:5080 \
 *   STREAM_URL=http://example.com/live/stream.m3u8 \
 *   npx tsx scripts/register_stream_source.ts
 *
 * 必要な Node.js バージョン: 18+ (fetch が組み込み)
 * tsx のインストール: npm install -D tsx  (または npx tsx で自動取得)
 */

// ── 引数パース (minimist 等なし、手書きで十分な量) ────────────────────────────
const args = process.argv.slice(2);

function flag(name: string): boolean {
  return args.includes(`--${name}`);
}

function opt(name: string, env?: string): string | undefined {
  const idx = args.indexOf(`--${name}`);
  if (idx !== -1 && args[idx + 1]) return args[idx + 1];
  if (env) return process.env[env];
  return undefined;
}

function required(name: string, env?: string): string {
  const v = opt(name, env);
  if (!v) {
    console.error(`ERROR: --${name} is required${env ? ` (or $${env})` : ""}`);
    process.exit(1);
  }
  return v;
}

if (flag("help") || flag("h")) {
  console.log(`
Usage:
  npx tsx scripts/register_stream_source.ts [options]

Options:
  --ams-url    <url>   AMS base URL              (env: AMS_URL,    default: http://localhost:5080)
  --app        <name>  AMS application name      (env: AMS_APP,    default: LiveApp)
  --stream-url <url>   HLS/RTMP/SRT URL to pull  (env: STREAM_URL, required unless --delete)
  --stream-id  <id>    Stream ID / key in AMS    (env: STREAM_ID,  default: ext-hls-source)
  --name       <name>  Human-readable label       (env: STREAM_NAME)
  --delete             Delete the stream source instead of creating it
  --help               Show this help
`);
  process.exit(0);
}

// ── Config ────────────────────────────────────────────────────────────────────
const amsUrl    = opt("ams-url",    "AMS_URL")    ?? "http://localhost:5080";
const app       = opt("app",        "AMS_APP")    ?? "LiveApp";
const streamId  = opt("stream-id",  "STREAM_ID")  ?? "ext-hls-source";
const streamName = opt("name",      "STREAM_NAME") ?? "External HLS Source";
const isDelete  = flag("delete");

const base = `${amsUrl.replace(/\/$/, "")}/${app}/rest/v2/broadcasts`;

// ── Fetch helper ──────────────────────────────────────────────────────────────
async function api<T>(method: string, url: string, body?: unknown): Promise<T> {
  const res = await fetch(url, {
    method,
    headers: { "Content-Type": "application/json", Accept: "application/json" },
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  if (!res.ok) {
    console.error(`HTTP ${res.status} ${res.statusText}: ${text}`);
    process.exit(1);
  }
  return text ? (JSON.parse(text) as T) : ({} as T);
}

// ── Main ──────────────────────────────────────────────────────────────────────
async function main(): Promise<void> {

  // ── Delete mode ─────────────────────────────────────────────────────────────
  if (isDelete) {
    console.log(`Deleting stream source '${streamId}' …`);
    const result = await api<Record<string, unknown>>("DELETE", `${base}/${streamId}`);
    console.log("Done:", result);
    return;
  }

  // ── Register mode ────────────────────────────────────────────────────────────
  const streamUrl = required("stream-url", "STREAM_URL");

  const payload = {
    streamId,
    name:      streamName,
    type:      "streamSource",  // AMS pull mode — AMS fetches from streamUrl
    streamUrl,
  };

  console.log("Registering stream source:");
  console.log(`  AMS       : ${amsUrl}/${app}`);
  console.log(`  Stream ID : ${streamId}`);
  console.log(`  Pull URL  : ${streamUrl}`);
  console.log("");

  const result = await api<Record<string, unknown>>("POST", `${base}/create`, payload);
  console.log("AMS response:", JSON.stringify(result, null, 2));

  const id = (result.streamId as string | undefined) ?? streamId;
  console.log(`
Stream registered. AMS is now pulling from:
  ${streamUrl}

View the re-published stream:
  HLS    : ${amsUrl}/${app}/streams/${id}.m3u8
  DASH   : ${amsUrl}/${app}/streams/${id}.mpd
  WebRTC : ${amsUrl}/${app}/play.html?id=${id}
`);
}

main().catch((err: unknown) => {
  console.error(err);
  process.exit(1);
});
